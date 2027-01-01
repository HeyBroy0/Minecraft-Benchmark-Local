package dev.mbl.agent;

import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import net.fabricmc.api.ClientModInitializer;
import net.fabricmc.fabric.api.client.event.lifecycle.v1.ClientChunkEvents;
import net.fabricmc.fabric.api.client.event.lifecycle.v1.ClientTickEvents;
import net.fabricmc.fabric.api.client.rendering.v1.level.LevelRenderEvents;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.time.Instant;

public final class MblClientControlAgent implements ClientModInitializer {
    private static final Logger LOG = LoggerFactory.getLogger("MBL Control Agent Client");
    private static final Path CONFIG_DIR = FabricLoader.getInstance().getConfigDir().resolve("mbl-control-agent");
    private static final Path TARGETS_FILE = CONFIG_DIR.resolve("visual-targets.json");
    private static final Path STATUS_FILE = CONFIG_DIR.resolve("client-status.json");

    private static JsonObject targets;
    private static String sessionId = "";
    private static String targetDimension = "minecraft:overworld";
    private static int targetY = 0;
    private static int minimumStableTicks = 100;
    private static int minimumRenderedFrames = 60;
    private static long clientTick;
    private static int stableLoadedTicks;
    private static int renderedFramesWithTargetsLoaded;
    private static int chunkLoadEvents;
    private static int chunkUnloadEvents;
    private static String lastWorldRenderUtc = "";

    @Override
    public void onInitializeClient() {
        ClientChunkEvents.CHUNK_LOAD.register((world, chunk) -> chunkLoadEvents++);
        ClientChunkEvents.CHUNK_UNLOAD.register((world, chunk) -> chunkUnloadEvents++);
        LevelRenderEvents.END_MAIN.register(context -> {
            Minecraft client = Minecraft.getInstance();
            if (allTargetChunksLoaded(client)) {
                renderedFramesWithTargetsLoaded++;
                lastWorldRenderUtc = Instant.now().toString();
            }
        });
        ClientTickEvents.END_CLIENT_TICK.register(MblClientControlAgent::onClientTick);
        LOG.info("MBL Control Agent client readiness monitor loaded.");
    }

    private static void onClientTick(Minecraft client) {
        clientTick++;
        if (targets == null && !loadTargets()) {
            return;
        }

        boolean allLoaded = allTargetChunksLoaded(client);
        if (allLoaded) {
            stableLoadedTicks++;
        } else {
            stableLoadedTicks = 0;
            renderedFramesWithTargetsLoaded = 0;
        }

        if (clientTick % 5 == 0) {
            writeStatus(client, allLoaded);
        }
    }

    private static boolean loadTargets() {
        if (!Files.isRegularFile(TARGETS_FILE)) {
            return false;
        }
        try {
            targets = JsonParser.parseString(Files.readString(TARGETS_FILE, StandardCharsets.UTF_8)).getAsJsonObject();
            sessionId = targets.has("sessionId") ? targets.get("sessionId").getAsString() : "";
            targetDimension = targets.has("dimension") ? targets.get("dimension").getAsString() : "minecraft:overworld";
            targetY = targets.has("y") ? targets.get("y").getAsInt() : 0;
            minimumStableTicks = targets.has("minimumStableTicks") ? targets.get("minimumStableTicks").getAsInt() : 100;
            minimumRenderedFrames = targets.has("minimumRenderedFrames") ? targets.get("minimumRenderedFrames").getAsInt() : 60;
            JsonArray chunks = targets.getAsJsonArray("chunks");
            if (chunks == null || chunks.isEmpty()) {
                throw new IllegalArgumentException("visual-targets.json must contain at least one target chunk.");
            }
            LOG.info("Loaded {} client-visible chunk targets for run {}.", chunks.size(), sessionId);
            return true;
        } catch (Exception error) {
            LOG.error("Could not read client visual targets.", error);
            targets = null;
            return false;
        }
    }

    private static boolean allTargetChunksLoaded(Minecraft client) {
        if (targets == null || client.level == null || client.player == null) {
            return false;
        }
        ClientLevel level = client.level;
        if (!targetDimension.equals(level.dimension().identifier().toString())) {
            return false;
        }
        JsonArray chunks = targets.getAsJsonArray("chunks");
        if (chunks == null || chunks.isEmpty()) {
            return false;
        }
        for (JsonElement element : chunks) {
            JsonObject chunk = element.getAsJsonObject();
            int chunkX = chunk.get("x").getAsInt();
            int chunkZ = chunk.get("z").getAsInt();
            BlockPos sample = new BlockPos((chunkX << 4) + 8, targetY, (chunkZ << 4) + 8);
            if (!level.hasChunkAt(sample)) {
                return false;
            }
        }
        return true;
    }

    private static int loadedTargetChunkCount(Minecraft client) {
        if (targets == null || client.level == null || client.player == null
                || !targetDimension.equals(client.level.dimension().identifier().toString())) {
            return 0;
        }
        JsonArray chunks = targets.getAsJsonArray("chunks");
        if (chunks == null) {
            return 0;
        }
        int loaded = 0;
        for (JsonElement element : chunks) {
            JsonObject chunk = element.getAsJsonObject();
            BlockPos sample = new BlockPos(
                    (chunk.get("x").getAsInt() << 4) + 8,
                    targetY,
                    (chunk.get("z").getAsInt() << 4) + 8);
            if (client.level.hasChunkAt(sample)) {
                loaded++;
            }
        }
        return loaded;
    }

    private static void writeStatus(Minecraft client, boolean allLoaded) {
        try {
            Files.createDirectories(CONFIG_DIR);
            JsonObject status = new JsonObject();
            status.addProperty("sessionId", sessionId);
            status.addProperty("clientTick", clientTick);
            status.addProperty("worldLoaded", client.level != null && client.player != null);
            status.addProperty("dimension", client.level == null ? "" : client.level.dimension().identifier().toString());
            JsonArray chunks = targets.getAsJsonArray("chunks");
            int targetCount = chunks == null ? 0 : chunks.size();
            int loadedCount = loadedTargetChunkCount(client);
            status.addProperty("targetChunkCount", targetCount);
            status.addProperty("loadedTargetChunkCount", loadedCount);
            status.addProperty("allTargetChunksLoaded", allLoaded);
            status.addProperty("stableLoadedTicks", stableLoadedTicks);
            status.addProperty("minimumStableTicks", minimumStableTicks);
            status.addProperty("renderedFramesWithTargetsLoaded", renderedFramesWithTargetsLoaded);
            status.addProperty("minimumRenderedFrames", minimumRenderedFrames);
            status.addProperty("chunkLoadEvents", chunkLoadEvents);
            status.addProperty("chunkUnloadEvents", chunkUnloadEvents);
            status.addProperty("lastWorldRenderUtc", lastWorldRenderUtc);
            status.addProperty("ready", allLoaded
                    && stableLoadedTicks >= minimumStableTicks
                    && renderedFramesWithTargetsLoaded >= minimumRenderedFrames);

            if (client.player != null) {
                JsonObject player = new JsonObject();
                player.addProperty("x", client.player.getX());
                player.addProperty("y", client.player.getY());
                player.addProperty("z", client.player.getZ());
                player.addProperty("yaw", client.player.getYRot());
                player.addProperty("pitch", client.player.getXRot());
                status.add("player", player);
            }

            Path temporary = STATUS_FILE.resolveSibling("client-status.json.tmp");
            Files.writeString(temporary, status.toString(), StandardCharsets.UTF_8);
            try {
                Files.move(temporary, STATUS_FILE, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            } catch (IOException ignored) {
                Files.move(temporary, STATUS_FILE, StandardCopyOption.REPLACE_EXISTING);
            }
        } catch (Exception error) {
            LOG.warn("Could not publish client readiness status.", error);
        }
    }
}
