package com.adilhanney.saber.digest;

import java.io.File;
import java.io.IOException;
import java.security.GeneralSecurityException;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.BinaryMessenger;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.StandardMethodCodec;

/** Registers on both the activity engine and the headless WorkManager engine. */
public final class SaberFileDigestPlugin implements FlutterPlugin {
    private MethodChannel channel;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        BinaryMessenger messenger = binding.getBinaryMessenger();
        channel = new MethodChannel(messenger, "saber.drive/file-digest",
                StandardMethodCodec.INSTANCE, messenger.makeBackgroundTaskQueue());
        channel.setMethodCallHandler((call, result) -> {
            if (!"digest".equals(call.method)) {
                result.notImplemented();
                return;
            }
            String path = call.argument("path");
            if (path == null) {
                result.error("argument", "Missing input", null);
                return;
            }
            try {
                boolean withMd5 = Boolean.TRUE.equals(call.argument("md5"));
                result.success(StreamingDigest.read(new File(path), withMd5));
            } catch (IOException | SecurityException | GeneralSecurityException e) {
                // No file names or local paths in log messages.
                result.error("verification", "Cannot verify file contents", null);
            }
        });
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        channel = null;
    }
}
