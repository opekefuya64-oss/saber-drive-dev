package com.adilhanney.saber.digest;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HashMap;
import java.util.Map;

/** Bounded memory, even for scanned handouts. No Flutter or Android dependencies. */
final class StreamingDigest {
    private StreamingDigest() {}

    static Map<String, Object> read(File file, boolean withMd5)
            throws IOException, NoSuchAlgorithmException {
        if (!file.isAbsolute() || !file.isFile()) {
            throw new IOException("Expected a regular file");
        }
        long expected = file.length();
        long modified = file.lastModified();
        long count = 0;
        MessageDigest hash = MessageDigest.getInstance("SHA-256");
        // MD5 is used only for compatibility with Drive metadata.
        MessageDigest md5 = withMd5 ? MessageDigest.getInstance("MD5") : null;
        try (FileInputStream source = new FileInputStream(file)) {
            byte[] buffer = new byte[256 * 1024];
            int n;
            while ((n = source.read(buffer)) != -1) {
                hash.update(buffer, 0, n);
                if (md5 != null) md5.update(buffer, 0, n);
                count += n;
            }
        }
        if (count != expected || count != file.length() || modified != file.lastModified()) {
            throw new IOException("File changed during verification");
        }
        Map<String, Object> result = new HashMap<>();
        result.put("size", count);
        result.put("sha256", hex(hash.digest()));
        if (md5 != null) result.put("md5", hex(md5.digest()));
        return result;
    }

    private static String hex(byte[] digest) {
        StringBuilder text = new StringBuilder(digest.length * 2);
        for (byte b : digest) {
            text.append(Character.forDigit((b >>> 4) & 15, 16));
            text.append(Character.forDigit(b & 15, 16));
        }
        return text.toString();
    }
}
