package com.adilhanney.saber.digest;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Map;

/** Run with a JDK, no Android device required. Inputs are generated, never private files. */
public final class StreamingDigestTest {
    public static void main(String[] args) throws Exception {
        Path path = Files.createTempFile("saber-sha-", ".bin");
        try {
            verify(path, 0, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                    "d41d8cd98f00b204e9800998ecf8427e");
            byte[] data = new byte[524291];
            for (int i = 0; i < 524288; ++i) data[i] = (byte) i;
            data[524288] = 97;
            data[524289] = 98;
            data[524290] = 99;
            Files.write(path, data);
            verify(path, data.length,
                    "0141ca1555fde2794f5ab74ccb92488fe4d0bc219b8e839d26dad16c99a5890a",
                    "7b65d8e64acde44247b0d70105386be6");
        } finally {
            Files.deleteIfExists(path);
        }
        try {
            StreamingDigest.read(path.toFile(), false);
            throw new AssertionError("Missing inputs must fail");
        } catch (IOException expected) {
            System.out.println("PASS empty, two full blocks plus three bytes, missing file");
        }
    }

    private static void verify(Path path, long size, String sha, String md5) throws Exception {
        Map<String, Object> result = StreamingDigest.read(path.toFile(), false);
        if (!result.equals(Map.of("size", size, "sha256", sha))) {
            throw new AssertionError("Wrong SHA-256");
        }
        result = StreamingDigest.read(path.toFile(), true);
        if (!result.equals(Map.of("size", size, "sha256", sha, "md5", md5))) {
            throw new AssertionError("Wrong dual checksums");
        }
    }
}
