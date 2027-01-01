package dev.mbl.agent;

import com.google.gson.Gson;
import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import net.fabricmc.api.ModInitializer;
import net.fabricmc.fabric.api.event.lifecycle.v1.ServerLifecycleEvents;
import net.fabricmc.fabric.api.event.lifecycle.v1.ServerTickEvents;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.commands.arguments.EntityAnchorArgument;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.world.InteractionHand;
import net.minecraft.world.item.ItemStack;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.network.chat.Component;
import net.minecraft.server.MinecraftServer;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Comparator;
import java.util.HashSet;
import java.util.Set;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.PriorityQueue;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadFactory;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

public final class MblControlAgent implements ModInitializer {
    private static final Logger LOG = LoggerFactory.getLogger("MBL Control Agent");
    private static final Gson JSON = new Gson();
    private static final int PROTOCOL = 1;
    private static final int MAX_LINE = 1_048_576;

    private final AtomicBoolean stopping = new AtomicBoolean(true);
    private final PriorityQueue<ScheduledTask> scheduled = new PriorityQueue<>(
            Comparator.comparingLong(ScheduledTask::targetTick));
    private final Map<String, CompletableFuture<JsonObject>> results = new ConcurrentHashMap<>();

    private volatile MinecraftServer server;
    private volatile long tick;
    private volatile String token;
    private volatile Path endpointFile;
    private ServerSocket listener;
    private ServerLevel preparedLevel;
    private final Set<net.minecraft.world.level.ChunkPos> agentForcedChunks = new HashSet<>();
    private ExecutorService acceptor;
    private ExecutorService clients;

    @Override
    public void onInitialize() {
        ServerLifecycleEvents.SERVER_STARTED.register(this::start);
        ServerLifecycleEvents.SERVER_STOPPING.register(ignored -> stop());
        ServerTickEvents.END_SERVER_TICK.register(this::endTick);
        LOG.info("MBL Control Agent loaded.");
    }

    private void start(MinecraftServer active) {
        stop();
        if (active.isDedicatedServer()) {
            LOG.info("Not starting: MBL Control Agent is for integrated single-player servers only.");
            return;
        }
        stopping.set(false);
        server = active;
        tick = 0;
        scheduled.clear();
        results.clear();
        token = newToken();
        try {
            listener = new ServerSocket();
            listener.setReuseAddress(true);
            listener.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), 8);
            acceptor = Executors.newSingleThreadExecutor(daemon("mbl-agent-accept"));
            clients = Executors.newFixedThreadPool(4, daemon("mbl-agent-client"));
            acceptor.execute(this::acceptLoop);

            Path directory = FabricLoader.getInstance().getConfigDir().resolve("mbl-control-agent");
            Files.createDirectories(directory);
            endpointFile = directory.resolve("endpoint.json");
            JsonObject endpoint = new JsonObject();
            endpoint.addProperty("protocolVersion", PROTOCOL);
            endpoint.addProperty("host", "127.0.0.1");
            endpoint.addProperty("port", listener.getLocalPort());
            endpoint.addProperty("token", token);
            endpoint.addProperty("createdAtUtc", java.time.Instant.now().toString());
            Path temporary = endpointFile.resolveSibling("endpoint.json.tmp");
            Files.writeString(temporary, JSON.toJson(endpoint), StandardCharsets.UTF_8);
            try {
                Files.move(temporary, endpointFile, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            } catch (IOException ignored) {
                Files.move(temporary, endpointFile, StandardCopyOption.REPLACE_EXISTING);
            }
            LOG.info("Listening on 127.0.0.1:{} (protocol {}).", listener.getLocalPort(), PROTOCOL);
        } catch (Exception error) {
            LOG.error("Could not start MBL Control Agent.", error);
            stop();
        }
    }

    private void stop() {
        stopping.set(true);
        if (preparedLevel != null) {
            for (net.minecraft.world.level.ChunkPos pos : agentForcedChunks) {
                try {
                    preparedLevel.setChunkForced(pos.x(), pos.z(), false);
                } catch (Throwable error) {
                    LOG.warn("Could not release agent chunk ticket {},{}.", pos.x(), pos.z(), error);
                }
            }
        }
        agentForcedChunks.clear();
        preparedLevel = null;
        close(listener);
        if (acceptor != null) acceptor.shutdownNow();
        if (clients != null) clients.shutdownNow();
        listener = null;
        acceptor = null;
        clients = null;
        if (endpointFile != null) {
            try { Files.deleteIfExists(endpointFile); }
            catch (IOException error) { LOG.warn("Could not remove endpoint file.", error); }
        }
        endpointFile = null;
        token = null;
        server = null;
    }

    private void endTick(MinecraftServer current) {
        if (stopping.get() || current != server) return;
        tick++;
        while (!scheduled.isEmpty() && scheduled.peek().targetTick() <= tick) {
            ScheduledTask task = scheduled.poll();
            try {
                JsonObject data = executeTask(task.request());
                data.addProperty("targetTick", task.targetTick());
                data.addProperty("executedTick", tick);
                data.addProperty("tickExact", task.targetTick() == tick);
                scheduleChildren(task.request(), data);
                task.future().complete(data);
            } catch (Throwable error) {
                task.future().completeExceptionally(error);
            }
        }
    }

    private void acceptLoop() {
        while (!stopping.get()) {
            try {
                Socket socket = listener.accept();
                if (!socket.getInetAddress().isLoopbackAddress()) {
                    close(socket);
                    continue;
                }
                clients.execute(() -> handle(socket));
            } catch (Exception error) {
                if (!stopping.get()) LOG.warn("Agent listener stopped.", error);
                return;
            }
        }
    }

    private void handle(Socket socket) {
        try (socket;
             BufferedReader in = new BufferedReader(new InputStreamReader(socket.getInputStream(), StandardCharsets.UTF_8));
             BufferedWriter out = new BufferedWriter(new OutputStreamWriter(socket.getOutputStream(), StandardCharsets.UTF_8))) {
            socket.setSoTimeout(120_000);
            String line = in.readLine();
            JsonObject response;
            try {
                if (line == null || line.length() > MAX_LINE) throw new IllegalArgumentException("Empty or oversized request.");
                JsonObject request = JsonParser.parseString(line).getAsJsonObject();
                String id = str(request, "id", "");
                if (!authenticated(request)) {
                    response = error(id, "Authentication failed.");
                } else {
                    try {
                        response = success(dispatch(request));
                        response.addProperty("id", id);
                    } catch (Throwable error) {
                        response = error(id, message(error));
                    }
                }
            } catch (Throwable error) {
                response = error(null, message(error));
            }
            out.write(JSON.toJson(response));
            out.newLine();
            out.flush();
        } catch (Exception error) {
            if (!stopping.get()) LOG.debug("Client disconnected: {}", error.getMessage());
        }
    }

    private JsonObject dispatch(JsonObject request) throws Exception {
        if ("awaitTask".equals(str(request, "op", ""))) {
            String id = str(request, "taskId", "");
            CompletableFuture<JsonObject> future = results.get(id);
            if (future == null) throw new IllegalArgumentException("Unknown or already collected taskId.");
            JsonObject data = await(future, 120);
            results.remove(id, future);
            return data;
        }
        MinecraftServer active = server;
        if (active == null || stopping.get()) throw new IllegalStateException("Integrated server is not ready.");
        CompletableFuture<JsonObject> response = new CompletableFuture<>();
        active.execute(() -> {
            try { response.complete(executeOnServerThread(request)); }
            catch (Throwable error) { response.completeExceptionally(error); }
        });
        return await(response, "prepareChunks".equals(str(request, "op", "")) ? 120 : 30);
    }

    private JsonObject executeOnServerThread(JsonObject request) {
        String op = str(request, "op", "");
        if ("schedule".equals(op)) {
            return schedule(number(request, "targetTick"), object(request, "task"));
        }
        if ("scheduleAfter".equals(op)) {
            long after = number(request, "afterTicks");
            if (after < 1) throw new IllegalArgumentException("afterTicks must be at least 1.");
            return schedule(tick + after, object(request, "task"));
        }
        JsonObject data = executeTask(request);
        scheduleChildren(request, data);
        return data;
    }

    private void scheduleChildren(JsonObject parent, JsonObject data) {
        if (!parent.has("scheduleAfter") || !parent.get("scheduleAfter").isJsonArray()) return;
        JsonArray childTasks = new JsonArray();
        for (JsonElement element : parent.getAsJsonArray("scheduleAfter")) {
            JsonObject specification = element.getAsJsonObject();
            long after = number(specification, "afterTicks");
            if (after < 1) throw new IllegalArgumentException("scheduleAfter.afterTicks must be at least 1.");
            childTasks.add(schedule(tick + after, object(specification, "task")));
        }
        data.add("scheduledTasks", childTasks);
    }

    private JsonObject schedule(long target, JsonObject request) {
        if (target <= tick) throw new IllegalArgumentException("Target tick must be in the future; current tick is " + tick + ".");
        String op = str(request, "op", "");
        if (!"snapshot".equals(op) && !"interact".equals(op)) {
            throw new IllegalArgumentException("Only snapshot and interact tasks can be scheduled.");
        }
        String id = UUID.randomUUID().toString();
        CompletableFuture<JsonObject> future = new CompletableFuture<>();
        scheduled.add(new ScheduledTask(target, request.deepCopy(), future));
        results.put(id, future);
        JsonObject data = new JsonObject();
        data.addProperty("taskId", id);
        data.addProperty("targetTick", target);
        data.addProperty("name", str(request, "name", op));
        return data;
    }

    private JsonObject executeTask(JsonObject request) {
        return switch (str(request, "op", "")) {
            case "status" -> status();
            case "teleportLook" -> teleport(request);
            case "interact" -> interact(request);
            case "snapshot" -> snapshot(request);
            case "prepareChunks" -> prepareChunks(request);
            case "chat" -> chat(request);
            default -> throw new IllegalArgumentException("Unsupported operation: " + str(request, "op", ""));
        };
    }

    private JsonObject status() {
        JsonObject data = new JsonObject();
        data.addProperty("protocolVersion", PROTOCOL);
        data.addProperty("agentVersion", "0.1.0");
        data.addProperty("serverTick", tick);
        JsonArray players = new JsonArray();
        for (ServerPlayer player : server.getPlayerList().getPlayers()) {
            JsonObject p = new JsonObject();
            p.addProperty("name", player.getGameProfile().name());
            p.addProperty("uuid", player.getUUID().toString());
            p.addProperty("dimension", player.level().dimension().identifier().toString());
            players.add(p);
        }
        data.add("players", players);
        return data;
    }

    private JsonObject teleport(JsonObject request) {
        ServerPlayer player = player(str(request, "player", ""));
        player.teleportTo(decimal(request, "x"), decimal(request, "y"), decimal(request, "z"));
        player.lookAt(EntityAnchorArgument.Anchor.EYES,
                new Vec3(decimal(request, "targetX"), decimal(request, "targetY"), decimal(request, "targetZ")));
        JsonObject data = new JsonObject();
        data.addProperty("player", player.getGameProfile().name());
        data.addProperty("x", player.getX());
        data.addProperty("y", player.getY());
        data.addProperty("z", player.getZ());
        data.addProperty("yaw", player.getYRot());
        data.addProperty("pitch", player.getXRot());
        data.addProperty("serverTick", tick);
        return data;
    }

    private JsonObject interact(JsonObject request) {
        ServerPlayer player = player(str(request, "player", ""));
        ServerLevel level = player.level();
        BlockPos pos = new BlockPos((int) number(request, "x"), (int) number(request, "y"), (int) number(request, "z"));
        if (!level.hasChunkAt(pos)) throw new IllegalStateException("Interaction chunk is not loaded: " + pos);
        if (!player.mayInteract(level, pos)) throw new IllegalStateException("Player may not interact with " + pos);
        Vec3 blockCenter = new Vec3(pos.getX() + .5, pos.getY() + .5, pos.getZ() + .5);
        if (player.distanceToSqr(blockCenter) > 36.0) throw new IllegalStateException("Interaction target exceeds the six-block safety radius.");
        double dx = player.getX() - blockCenter.x;
        double dy = player.getY() - blockCenter.y;
        double dz = player.getZ() - blockCenter.z;
        Direction hitFace;
        Vec3 hitPosition;
        if (Math.abs(dx) >= Math.abs(dy) && Math.abs(dx) >= Math.abs(dz)) {
            hitFace = dx >= 0 ? Direction.EAST : Direction.WEST;
            hitPosition = new Vec3(pos.getX() + (dx >= 0 ? 1.0 : 0.0), blockCenter.y, blockCenter.z);
        } else if (Math.abs(dy) >= Math.abs(dz)) {
            hitFace = dy >= 0 ? Direction.UP : Direction.DOWN;
            hitPosition = new Vec3(blockCenter.x, pos.getY() + (dy >= 0 ? 1.0 : 0.0), blockCenter.z);
        } else {
            hitFace = dz >= 0 ? Direction.SOUTH : Direction.NORTH;
            hitPosition = new Vec3(blockCenter.x, blockCenter.y, pos.getZ() + (dz >= 0 ? 1.0 : 0.0));
        }

        BlockState before = level.getBlockState(pos);
        String blockId = BuiltInRegistries.BLOCK.getKey(before.getBlock()).toString();
        String expectedBlock = str(request, "expectedBlock", "");
        if (!expectedBlock.isBlank() && !expectedBlock.equals(blockId)) {
            throw new IllegalStateException("Expected " + expectedBlock + " at " + pos + " but found " + blockId + ".");
        }
        if (request.has("expectedProperties") && request.get("expectedProperties").isJsonObject()) {
            JsonObject actual = blockJson(before, pos).getAsJsonObject("properties");
            for (Map.Entry<String, JsonElement> entry : request.getAsJsonObject("expectedProperties").entrySet()) {
                String got = actual.has(entry.getKey()) ? actual.get(entry.getKey()).getAsString() : null;
                String wanted = entry.getValue().getAsString();
                if (!wanted.equals(got)) throw new IllegalStateException("Expected property " + entry.getKey() + "=" + wanted + " but found " + got + ".");
            }
        }

        BlockHitResult hit = new BlockHitResult(hitPosition, hitFace, pos, false);
        InteractionResult result = player.gameMode.useItemOn(player, level, ItemStack.EMPTY, InteractionHand.MAIN_HAND, hit);
        BlockState after = level.getBlockState(pos);
        JsonObject data = new JsonObject();
        data.addProperty("player", player.getGameProfile().name());
        data.addProperty("interactionTick", tick);
        data.addProperty("interactionResult", result.toString());
        data.addProperty("accepted", result.consumesAction());
        data.add("before", blockJson(before, pos));
        data.add("after", blockJson(after, pos));
        return data;
    }

    private JsonObject snapshot(JsonObject request) {
        JsonArray positions = request.getAsJsonArray("positions");
        if (positions == null || positions.size() > 4096) throw new IllegalArgumentException("snapshot requires up to 4096 positions.");
        JsonArray blocks = new JsonArray();
        ServerLevel level = player(str(request, "player", "")).level();
        for (JsonElement element : positions) {
            JsonObject p = element.getAsJsonObject();
            BlockPos pos = new BlockPos((int) number(p, "x"), (int) number(p, "y"), (int) number(p, "z"));
            JsonObject observation = new JsonObject();
            observation.addProperty("x", pos.getX());
            observation.addProperty("y", pos.getY());
            observation.addProperty("z", pos.getZ());
            boolean loaded = level.hasChunkAt(pos);
            observation.addProperty("loaded", loaded);
            if (loaded) observation.add("state", blockJson(level.getBlockState(pos), pos));
            blocks.add(observation);
        }
        JsonObject data = new JsonObject();
        data.addProperty("serverTick", tick);
        data.add("blocks", blocks);
        return data;
    }

    private JsonObject prepareChunks(JsonObject request) {
        ServerPlayer player = player(str(request, "player", ""));
        JsonArray positions = request.getAsJsonArray("positions");
        if (positions == null || positions.isEmpty() || positions.size() > 4096) {
            throw new IllegalArgumentException("prepareChunks requires 1 to 4096 block positions.");
        }
        ServerLevel level = player.level();
        java.util.Set<net.minecraft.world.level.ChunkPos> requestedChunks = new java.util.LinkedHashSet<>();
        for (JsonElement element : positions) {
            JsonObject p = element.getAsJsonObject();
            int x = (int) number(p, "x");
            int z = (int) number(p, "z");
            requestedChunks.add(new net.minecraft.world.level.ChunkPos(x >> 4, z >> 4));
        }
        if (requestedChunks.size() > 256) {
            throw new IllegalArgumentException("prepareChunks supports at most 256 unique chunks per request (vanilla force-load limit).");
        }
        JsonArray loaded = new JsonArray();
        preparedLevel = level;
        for (net.minecraft.world.level.ChunkPos chunkPos : requestedChunks) {
            long key = ((long) chunkPos.x() & 0xffffffffL) | ((long) chunkPos.z() << 32);
            boolean wasForced = level.getForceLoadedChunks().contains(key);
            if (!wasForced) {
                boolean forced = level.setChunkForced(chunkPos.x(), chunkPos.z(), true);
                if (!forced) {
                    throw new IllegalStateException("Minecraft refused to force-load chunk " + chunkPos.x() + "," + chunkPos.z() + ".");
                }
                agentForcedChunks.add(chunkPos);
            }
            // Keep distant corridor chunks resident after this request returns.
            level.getChunk(chunkPos.x(), chunkPos.z());
            boolean isLoaded = level.hasChunkAt(new BlockPos(chunkPos.x() << 4, player.blockPosition().getY(), chunkPos.z() << 4));
            JsonObject item = new JsonObject();
            item.addProperty("chunkX", chunkPos.x());
            item.addProperty("chunkZ", chunkPos.z());
            item.addProperty("wasAlreadyForced", wasForced);
            item.addProperty("forcedByAgent", !wasForced);
            item.addProperty("loaded", isLoaded);
            loaded.add(item);
            if (!isLoaded) {
                throw new IllegalStateException("Chunk did not reach loaded state after force-loading: " + chunkPos.x() + "," + chunkPos.z());
            }
        }
        JsonObject data = new JsonObject();
        data.addProperty("serverTick", tick);
        data.addProperty("dimension", level.dimension().identifier().toString());
        data.addProperty("requestedChunkCount", requestedChunks.size());
        data.add("chunks", loaded);
        return data;
    }

    private JsonObject blockJson(BlockState state, BlockPos pos) {
        JsonObject data = new JsonObject();
        data.addProperty("x", pos.getX());
        data.addProperty("y", pos.getY());
        data.addProperty("z", pos.getZ());
        data.addProperty("blockId", BuiltInRegistries.BLOCK.getKey(state.getBlock()).toString());
        JsonObject properties = new JsonObject();
        state.getValues().forEach(value -> properties.addProperty(
                value.property().getName(), value.valueName()));
        data.add("properties", properties);
        return data;
    }

    private JsonObject chat(JsonObject request) {
        ServerPlayer player = player(str(request, "player", ""));
        String message = str(request, "message", "done");
        server.getPlayerList().broadcastSystemMessage(Component.literal(message), false);
        JsonObject data = new JsonObject();
        data.addProperty("sent", true);
        data.addProperty("player", player.getGameProfile().name());
        data.addProperty("message", message);
        data.addProperty("serverTick", tick);
        return data;
    }

    private ServerPlayer player(String name) {
        List<ServerPlayer> players = server.getPlayerList().getPlayers();
        if (name == null || name.isBlank()) {
            if (players.isEmpty()) throw new IllegalStateException("No player is connected.");
            return players.get(0);
        }
        return players.stream().filter(p -> p.getGameProfile().name().equalsIgnoreCase(name))
                .findFirst().orElseThrow(() -> new IllegalStateException("Player is not connected: " + name));
    }

    private boolean authenticated(JsonObject request) {
        String supplied = str(request, "token", "");
        String expected = token;
        return expected != null && !supplied.isBlank()
                && MessageDigest.isEqual(supplied.getBytes(StandardCharsets.UTF_8), expected.getBytes(StandardCharsets.UTF_8));
    }

    private static JsonObject success(JsonObject data) {
        JsonObject out = new JsonObject();
        out.addProperty("ok", true);
        out.add("data", data);
        return out;
    }

    private static JsonObject error(String id, String message) {
        JsonObject out = new JsonObject();
        out.addProperty("ok", false);
        if (id != null) out.addProperty("id", id);
        out.addProperty("error", message);
        return out;
    }

    private static JsonObject await(CompletableFuture<JsonObject> future, int seconds) throws Exception {
        try { return future.get(seconds, TimeUnit.SECONDS); }
        catch (ExecutionException error) { throw new IllegalStateException(message(error.getCause())); }
    }

    private static String newToken() {
        byte[] bytes = new byte[32];
        new SecureRandom().nextBytes(bytes);
        return HexFormat.of().formatHex(bytes);
    }

    private static ThreadFactory daemon(String name) {
        AtomicInteger number = new AtomicInteger();
        return task -> {
            Thread thread = new Thread(task, name + "-" + number.incrementAndGet());
            thread.setDaemon(true);
            return thread;
        };
    }

    private static String str(JsonObject object, String key, String fallback) {
        return object.has(key) && !object.get(key).isJsonNull() ? object.get(key).getAsString() : fallback;
    }

    private static long number(JsonObject object, String key) {
        if (!object.has(key) || object.get(key).isJsonNull()) throw new IllegalArgumentException("Missing number: " + key);
        return object.get(key).getAsLong();
    }

    private static double decimal(JsonObject object, String key) {
        if (!object.has(key) || object.get(key).isJsonNull()) throw new IllegalArgumentException("Missing number: " + key);
        return object.get(key).getAsDouble();
    }

    private static JsonObject object(JsonObject parent, String key) {
        if (!parent.has(key) || !parent.get(key).isJsonObject()) throw new IllegalArgumentException("Missing object: " + key);
        return parent.getAsJsonObject(key);
    }

    private static String message(Throwable error) {
        Throwable current = error;
        while (current.getCause() != null && current.getCause() != current) current = current.getCause();
        return current.getMessage() == null ? current.getClass().getSimpleName() : current.getMessage();
    }

    private static void close(AutoCloseable value) {
        if (value == null) return;
        try { value.close(); } catch (Exception ignored) { }
    }

    private record ScheduledTask(long targetTick, JsonObject request, CompletableFuture<JsonObject> future) { }
}
