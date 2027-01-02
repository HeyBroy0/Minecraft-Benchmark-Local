package dev.mbl.agent.mixin;

import dev.mbl.agent.MblControlAgent;
import net.minecraft.server.level.ServerLevel;
import java.util.function.BooleanSupplier;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ServerLevel.class)
public abstract class ServerLevelTickMixin {
    @Inject(method = "tick", at = @At("HEAD"))
    private void mbl$beginWorldTick(BooleanSupplier haveTime, CallbackInfo callbackInfo) {
        MblControlAgent.recordDimensionTickStart((ServerLevel) (Object) this);
    }

    @Inject(method = "tick", at = @At("TAIL"))
    private void mbl$endWorldTick(BooleanSupplier haveTime, CallbackInfo callbackInfo) {
        MblControlAgent.recordDimensionTickEnd((ServerLevel) (Object) this);
    }
}
