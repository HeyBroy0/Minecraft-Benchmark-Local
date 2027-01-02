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
import net.minecraft.server.permissions.LevelBasedPermissionSet;
import net.minecraft.world.InteractionResult;
import net.minecraft.world.entity.npc.villager.Villager;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.levelgen.Heightmap;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.Vec3;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.lang.management.ManagementFactory;
import java.lang.management.ThreadInfo;
import java.lang.management.ThreadMXBean;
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
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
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
import java.util.concurrent.atomic.AtomicLong;

public final class MblControlAgent implements ModInitializer {
    private static final Logger LOG = LoggerFactory.getLogger("MBL Control Agent");
    private static volatile MblControlAgent INSTANCE;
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
    private final Map<ServerLevel, Set<net.minecraft.world.level.ChunkPos>> dimensionForcedChunks = new ConcurrentHashMap<>();
    private volatile BenchmarkCapture benchmarkCapture;
    private volatile boolean benchmarkActive;
    private final AtomicInteger activeDimensionTicks = new AtomicInteger();
    private final AtomicInteger maxConcurrentDimensionTicks = new AtomicInteger();
    private ExecutorService acceptor;
    private ExecutorService clients;

    @Override
    public void onInitialize() {
        INSTANCE = this;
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
        for (Map.Entry<ServerLevel, Set<net.minecraft.world.level.ChunkPos>> entry : dimensionForcedChunks.entrySet()) {
            for (net.minecraft.world.level.ChunkPos pos : entry.getValue()) {
                try { entry.getKey().setChunkForced(pos.x(), pos.z(), false); }
                catch (Throwable error) { LOG.warn("Could not release dimension chunk {},{}.", pos.x(), pos.z(), error); }
            }
        }
        dimensionForcedChunks.clear();
        benchmarkActive = false;
        benchmarkCapture = null;
        activeDimensionTicks.set(0);
        maxConcurrentDimensionTicks.set(0);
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
            case "prepareDimensionChunks" -> prepareDimensionChunks(request);
            case "releaseDimensionChunks" -> releaseDimensionChunks(request);
            case "runCommands" -> runCommands(request);
            case "countVillagers" -> countVillagers(request);
            case "benchmarkStart" -> benchmarkStart(request);
            case "benchmarkStop" -> benchmarkStop();
            case "chat" -> chat(request);
            default -> throw new IllegalArgumentException("Unsupported operation: " + str(request, "op", ""));
        };
    }

    private JsonObject status() {
        JsonObject data = new JsonObject();
        data.addProperty("protocolVersion", PROTOCOL);
        data.addProperty("agentVersion", "0.1.0");
        data.addProperty("serverTick", tick);
        data.addProperty("tickRate", server.overworld().tickRateManager().tickrate());
        ServerLevel overworld = server.overworld();
        BlockPos spawn = overworld.getSharedSpawnPos();
        data.addProperty("worldSeed", overworld.getSeed());
        data.addProperty("spawnX", spawn.getX());
        data.addProperty("spawnY", spawn.getY());
        data.addProperty("spawnZ", spawn.getZ());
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


    private ServerLevel findDimension(String id) {
        if (id == null || id.isBlank()) throw new IllegalArgumentException("Dimension identifier is required.");
        for (ServerLevel level : server.getAllLevels()) {
            if (id.equals(level.dimension().identifier().toString())) return level;
        }
        throw new IllegalArgumentException("Dimension is not available in this world: " + id);
    }

    private JsonObject prepareDimensionChunks(JsonObject request) {
        String dimensionId = str(request, "dimension", "");
        ServerLevel level = findDimension(dimensionId);
        JsonArray chunks = request.getAsJsonArray("chunks");
        if (chunks == null || chunks.isEmpty() || chunks.size() > 128) {
            throw new IllegalArgumentException("prepareDimensionChunks requires 1 to 128 chunk coordinates.");
        }
        Set<net.minecraft.world.level.ChunkPos> owned =
                dimensionForcedChunks.computeIfAbsent(level, ignored -> ConcurrentHashMap.newKeySet());
        JsonArray loaded = new JsonArray();
        for (JsonElement element : chunks) {
            JsonObject item = element.getAsJsonObject();
            int x = (int) number(item, "x");
            int z = (int) number(item, "z");
            net.minecraft.world.level.ChunkPos pos = new net.minecraft.world.level.ChunkPos(x, z);
            long key = ((long) x & 0xffffffffL) | ((long) z << 32);
            boolean wasForced = level.getForceLoadedChunks().contains(key);
            if (!wasForced) {
                if (!level.setChunkForced(x, z, true)) {
                    throw new IllegalStateException("Minecraft refused to force-load " + dimensionId + " chunk " + x + "," + z + ".");
                }
                owned.add(pos);
            }
            level.getChunk(x, z);
            JsonObject result = new JsonObject();
            result.addProperty("chunkX", x);
            result.addProperty("chunkZ", z);
            result.addProperty("wasAlreadyForced", wasForced);
            result.addProperty("loaded", true);
            loaded.add(result);
        }
        int fixtureX = (int) number(request, "fixtureX");
        int fixtureZ = (int) number(request, "fixtureZ");
        int fixtureRadius = request.has("fixtureRadius") ? (int) number(request, "fixtureRadius") : 6;
        int maximumSurfaceY = level.getMinY();
        for (int x = fixtureX - fixtureRadius; x <= fixtureX + fixtureRadius; x++) {
            for (int z = fixtureZ - fixtureRadius; z <= fixtureZ + fixtureRadius; z++) {
                maximumSurfaceY = Math.max(maximumSurfaceY,
                        level.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x, z));
            }
        }
        JsonObject data = new JsonObject();
        data.addProperty("dimension", dimensionId);
        data.addProperty("requestedChunkCount", chunks.size());
        data.addProperty("surfaceY", maximumSurfaceY);
        data.addProperty("platformY", maximumSurfaceY + 2);
        data.addProperty("fixtureX", fixtureX);
        data.addProperty("fixtureZ", fixtureZ);
        data.addProperty("serverTick", tick);
        data.add("chunks", loaded);
        return data;
    }

    private JsonObject releaseDimensionChunks(JsonObject request) {
        JsonArray dimensions = request.getAsJsonArray("dimensions");
        Set<String> requested = new HashSet<>();
        if (dimensions != null) {
            for (JsonElement element : dimensions) requested.add(element.getAsString());
        }
        JsonObject released = new JsonObject();
        for (Map.Entry<ServerLevel, Set<net.minecraft.world.level.ChunkPos>> entry : dimensionForcedChunks.entrySet()) {
            String id = entry.getKey().dimension().identifier().toString();
            if (!requested.isEmpty() && !requested.contains(id)) continue;
            int count = 0;
            for (net.minecraft.world.level.ChunkPos pos : entry.getValue()) {
                if (entry.getKey().setChunkForced(pos.x(), pos.z(), false)) count++;
            }
            released.addProperty(id, count);
            entry.getValue().clear();
        }
        return released;
    }

    private JsonObject runCommands(JsonObject request) {
        String dimensionId = str(request, "dimension", "");
        ServerLevel level = findDimension(dimensionId);
        JsonArray commands = request.getAsJsonArray("commands");
        if (commands == null || commands.isEmpty() || commands.size() > 128) {
            throw new IllegalArgumentException("runCommands requires 1 to 128 commands.");
        }
        JsonArray results = new JsonArray();
        for (JsonElement element : commands) {
            String command = element.getAsString();
            if (command.isBlank() || command.length() > 4096) {
                throw new IllegalArgumentException("Command is empty or exceeds 4096 characters.");
            }
            server.getCommands().performPrefixedCommand(
                    server.createCommandSourceStack().withLevel(level).withPermission(LevelBasedPermissionSet.GAMEMASTER), command);
            JsonObject item = new JsonObject();
            item.addProperty("command", command);
            item.addProperty("submitted", true);
            results.add(item);
        }
        JsonObject data = new JsonObject();
        data.addProperty("dimension", dimensionId);
        data.addProperty("serverTick", tick);
        data.add("commands", results);
        return data;
    }

    public static void recordDimensionTickStart(ServerLevel level) {
        MblControlAgent active = INSTANCE;
        if (active != null) active.startWorldTick(level);
    }

    public static void recordDimensionTickEnd(ServerLevel level) {
        MblControlAgent active = INSTANCE;
        if (active != null) active.endWorldTick(level);
    }

    private JsonObject countVillagers(JsonObject request) {
        String dimensionId = str(request, "dimension", "");
        ServerLevel level = findDimension(dimensionId);
        AABB bounds = new AABB(
                decimal(request, "minX"), decimal(request, "minY"), decimal(request, "minZ"),
                decimal(request, "maxX"), decimal(request, "maxY"), decimal(request, "maxZ"));
        int count = level.getEntitiesOfClass(Villager.class, bounds).size();
        JsonObject data = new JsonObject();
        data.addProperty("dimension", dimensionId);
        data.addProperty("villagerCount", count);
        data.addProperty("serverTick", tick);
        return data;
    }

    private void startWorldTick(ServerLevel level) {
        BenchmarkCapture capture = benchmarkCapture;
        if (!benchmarkActive || capture == null) return;
        DimensionStats stats = capture.dimensions.get(level.dimension().identifier().toString());
        if (stats == null) return;
        long now = System.nanoTime();
        stats.currentTickStartNanos.set(now);
        Thread thread = Thread.currentThread();
        stats.threadIds.add(thread.getId());
        stats.threadNames.put(thread.getId(), thread.getName());
        int active = activeDimensionTicks.incrementAndGet();
        maxConcurrentDimensionTicks.accumulateAndGet(active, Math::max);
    }

    private void endWorldTick(ServerLevel level) {
        BenchmarkCapture capture = benchmarkCapture;
        if (!benchmarkActive || capture == null) return;
        DimensionStats stats = capture.dimensions.get(level.dimension().identifier().toString());
        if (stats == null) return;
        long startedAt = stats.currentTickStartNanos.getAndSet(0L);
        if (startedAt != 0L) stats.worldTickNanos.addAndGet(System.nanoTime() - startedAt);
        long worldTicks = stats.worldTicks.incrementAndGet();
        Thread thread = Thread.currentThread();
        stats.threadIds.add(thread.getId());
        stats.threadNames.put(thread.getId(), thread.getName());

        // A controlled light-source toggle keeps light-engine work active during the
        // measurement window instead of measuring only a one-time setup operation.
        if (!stats.lightPositions.isEmpty() && worldTicks % 5L == 0L) {
            int index = (int) ((worldTicks / 5L - 1L) % stats.lightPositions.size());
            BlockPos pos = stats.lightPositions.get(index);
            BlockState beforeState = level.getBlockState(pos);
            BlockState next = beforeState.isAir()
                    ? Blocks.SEA_LANTERN.defaultBlockState()
                    : Blocks.AIR.defaultBlockState();
            if (level.setBlock(pos, next, 3)) stats.lightUpdates.incrementAndGet();
        }
        activeDimensionTicks.decrementAndGet();
    }

    private JsonObject benchmarkStart(JsonObject request) {
        if (benchmarkActive) throw new IllegalStateException("A benchmark measurement is already active.");
        JsonArray dimensionArray = request.getAsJsonArray("dimensions");
        if (dimensionArray == null || dimensionArray.isEmpty() || dimensionArray.size() > 3) {
            throw new IllegalArgumentException("benchmarkStart requires one to three dimensions.");
        }
        Map<String, DimensionStats> dimensions = new ConcurrentHashMap<>();
        for (JsonElement element : dimensionArray) {
            JsonObject item = element.getAsJsonObject();
            String id = str(item, "dimension", "");
            findDimension(id);
            DimensionStats stats = new DimensionStats();
            JsonArray lights = item.getAsJsonArray("lights");
            if (lights != null) {
                for (JsonElement lightElement : lights) {
                    JsonObject light = lightElement.getAsJsonObject();
                    stats.lightPositions.add(new BlockPos(
                            (int) number(light, "x"),
                            (int) number(light, "y"),
                            (int) number(light, "z")));
                }
            }
            dimensions.put(id, stats);
        }
        float originalTickRate = server.overworld().tickRateManager().tickrate();
        float targetTickRate = request.has("targetTickRate")
                ? (float) decimal(request, "targetTickRate") : 100.0F;
        if (!Float.isFinite(targetTickRate) || targetTickRate < 20.0F || targetTickRate > 100.0F) {
            throw new IllegalArgumentException("targetTickRate must be between 20 and 100 TPS.");
        }
        server.overworld().tickRateManager().setTickRate(targetTickRate);
        Thread thread = Thread.currentThread();
        BenchmarkCapture capture = new BenchmarkCapture(
                System.nanoTime(), tick, thread.getId(), currentThreadCpuSamples(), dimensions,
                originalTickRate, targetTickRate);
        activeDimensionTicks.set(0);
        maxConcurrentDimensionTicks.set(0);
        benchmarkCapture = capture;
        benchmarkActive = true;
        JsonObject data = new JsonObject();
        data.addProperty("started", true);
        data.addProperty("startTick", tick);
        data.addProperty("serverThreadId", thread.getId());
        data.addProperty("serverThreadName", thread.getName());
        data.addProperty("threadCpuTimeAvailable", capture.threadCpuBefore != null);
        data.addProperty("targetTickRate", targetTickRate);
        data.addProperty("previousTickRate", originalTickRate);
        data.addProperty("dimensions", dimensions.size());
        return data;
    }

    private JsonObject benchmarkStop() {
        BenchmarkCapture capture = benchmarkCapture;
        if (!benchmarkActive || capture == null) {
            throw new IllegalStateException("No benchmark measurement is active.");
        }
        benchmarkActive = false;
        Map<Long, ThreadCpuSample> after = currentThreadCpuSamples();
        long elapsedNanos = Math.max(1L, System.nanoTime() - capture.startNanos);
        long serverTicks = Math.max(0L, tick - capture.startTick);
        long serverThreadCpu = 0L;
        long totalThreadCpu = 0L;
        long dimensionWorkerCpu = 0L;
        Set<Long> dimensionThreadIds = new HashSet<>();
        for (DimensionStats stats : capture.dimensions.values()) dimensionThreadIds.addAll(stats.threadIds);
        JsonArray threadResults = new JsonArray();
        if (after != null && capture.threadCpuBefore != null) {
            for (Map.Entry<Long, ThreadCpuSample> entry : after.entrySet()) {
                ThreadCpuSample before = capture.threadCpuBefore.get(entry.getKey());
                if (before == null) continue;
                long delta = Math.max(0L, entry.getValue().cpuNanos - before.cpuNanos);
                totalThreadCpu += delta;
                boolean isServerThread = entry.getKey() == capture.serverThreadId;
                boolean isDimensionWorker = dimensionThreadIds.contains(entry.getKey()) && !isServerThread;
                if (isServerThread) serverThreadCpu = delta;
                if (isDimensionWorker) dimensionWorkerCpu += delta;
                JsonObject thread = new JsonObject();
                thread.addProperty("id", entry.getKey());
                thread.addProperty("name", entry.getValue().name);
                thread.addProperty("cpuMilliseconds", delta / 1_000_000.0);
                thread.addProperty("serverThread", isServerThread);
                thread.addProperty("dimensionWorker", isDimensionWorker);
                threadResults.add(thread);
            }
        }

        JsonArray dimensionResults = new JsonArray();
        for (Map.Entry<String, DimensionStats> entry : capture.dimensions.entrySet()) {
            DimensionStats stats = entry.getValue();
            JsonObject item = new JsonObject();
            item.addProperty("dimension", entry.getKey());
            item.addProperty("worldTicks", stats.worldTicks.get());
            item.addProperty("totalWorldTickMilliseconds", stats.worldTickNanos.get() / 1_000_000.0);
            item.addProperty("averageWorldTickMilliseconds",
                    stats.worldTicks.get() == 0 ? 0.0
                            : stats.worldTickNanos.get() / 1_000_000.0 / stats.worldTicks.get());
            item.addProperty("lightUpdatesCompleted", stats.lightUpdates.get());
            JsonArray workers = new JsonArray();
            for (Long id : stats.threadIds) {
                JsonObject worker = new JsonObject();
                worker.addProperty("threadId", id);
                worker.addProperty("threadName", stats.threadNames.getOrDefault(id, ""));
                worker.addProperty("serverThread", id == capture.serverThreadId);
                workers.add(worker);
            }
            item.add("tickThreads", workers);
            dimensionResults.add(item);
        }

        JsonObject data = new JsonObject();
        data.addProperty("elapsedMilliseconds", elapsedNanos / 1_000_000.0);
        data.addProperty("serverTickDelta", serverTicks);
        data.addProperty("serverTicksPerSecond", serverTicks * 1_000_000_000.0 / elapsedNanos);
        data.addProperty("targetTickRate", capture.targetTickRate);
        data.addProperty("tickRateRestoredTo", capture.originalTickRate);
        data.addProperty("serverThreadCpuMilliseconds", serverThreadCpu / 1_000_000.0);
        data.addProperty("dimensionWorkerCpuMilliseconds", dimensionWorkerCpu / 1_000_000.0);
        data.addProperty("totalThreadCpuMilliseconds", totalThreadCpu / 1_000_000.0);
        data.addProperty("maxConcurrentDimensionTicks", maxConcurrentDimensionTicks.get());
        data.addProperty("distinctDimensionTickThreads", dimensionThreadIds.size());
        data.addProperty("threadCpuTimeAvailable", after != null && capture.threadCpuBefore != null);
        data.addProperty("serverThreadId", capture.serverThreadId);
        data.add("dimensions", dimensionResults);
        data.add("threads", threadResults);
        server.overworld().tickRateManager().setTickRate(capture.originalTickRate);
        benchmarkCapture = null;
        return data;
    }

    private Map<Long, ThreadCpuSample> currentThreadCpuSamples() {
        ThreadMXBean bean = ManagementFactory.getThreadMXBean();
        if (!bean.isThreadCpuTimeSupported()) return null;
        try {
            if (!bean.isThreadCpuTimeEnabled()) bean.setThreadCpuTimeEnabled(true);
        } catch (SecurityException ignored) { return null; }
        if (!bean.isThreadCpuTimeEnabled()) return null;
        long[] ids = bean.getAllThreadIds();
        ThreadInfo[] infos = bean.getThreadInfo(ids);
        Map<Long, ThreadCpuSample> samples = new HashMap<>();
        for (int i = 0; i < ids.length; i++) {
            if (infos[i] == null) continue;
            long cpu = bean.getThreadCpuTime(ids[i]);
            if (cpu >= 0L) samples.put(ids[i], new ThreadCpuSample(infos[i].getThreadName(), cpu));
        }
        return samples;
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

    private static final class DimensionStats {
        final AtomicLong worldTicks = new AtomicLong();
        final AtomicLong worldTickNanos = new AtomicLong();
        final AtomicLong lightUpdates = new AtomicLong();
        final AtomicLong currentTickStartNanos = new AtomicLong();
        final Set<Long> threadIds = ConcurrentHashMap.newKeySet();
        final Map<Long, String> threadNames = new ConcurrentHashMap<>();
        final List<BlockPos> lightPositions = new ArrayList<>();
    }

    private record ThreadCpuSample(String name, long cpuNanos) { }

    private static final class BenchmarkCapture {
        final long startNanos;
        final long startTick;
        final long serverThreadId;
        final Map<Long, ThreadCpuSample> threadCpuBefore;
        final Map<String, DimensionStats> dimensions;
        final float originalTickRate;
        final float targetTickRate;

        BenchmarkCapture(long startNanos, long startTick, long serverThreadId,
                         Map<Long, ThreadCpuSample> threadCpuBefore,
                         Map<String, DimensionStats> dimensions,
                         float originalTickRate, float targetTickRate) {
            this.startNanos = startNanos;
            this.startTick = startTick;
            this.serverThreadId = serverThreadId;
            this.threadCpuBefore = threadCpuBefore;
            this.dimensions = dimensions;
            this.originalTickRate = originalTickRate;
            this.targetTickRate = targetTickRate;
        }
    }

    private record ScheduledTask(long targetTick, JsonObject request, CompletableFuture<JsonObject> future) { }
}
