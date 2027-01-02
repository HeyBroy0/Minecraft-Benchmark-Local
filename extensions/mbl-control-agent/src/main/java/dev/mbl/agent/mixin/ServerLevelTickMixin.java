package dev.mbl.agent.mixin;

import dev.mbl.agent.MblControlAgent;
import net.minecraft.server.level.ServerLevel;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ServerLevel.class)
public abstract class ServerLevelTickMixin {
    @Inject(method = "tick", at = @At("HEAD"))
    private void mbl$beginWorldTick(CallbackInfo callbackInfo) {
        MblControlAgent.recordDimensionTickStart((ServerLevel) (Object) this);
    }

    @Inject(method = "tick", at = @At("TAIL"))
    private void mbl$endWorldTick(CallbackInfo callbackInfo) {
        MblControlAgent.recordDimensionTickEnd((ServerLevel) (Object) this);
    }
}
