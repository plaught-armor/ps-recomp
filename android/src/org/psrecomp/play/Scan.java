package org.psrecomp.play;

import java.io.BufferedReader;
import java.io.File;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.FileInputStream;
import java.io.RandomAccessFile;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.Enumeration;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;

/**
 * Looks through directories for PS1 and PS2 discs, told by what is on the
 * disc and not by its name: a .iso, a .bin, or a .cue with its .bin files,
 * whose file system holds a console's start file. It only reads. Nothing of
 * Android is used here, so it runs on any Java.
 */
final class Scan {
    private static final int MAX_DEPTH = 16;
    private static final int SECTOR = 2048;
    private static final long PACKED_MIN = 5_000_000; // smaller than any game
    private static final Pattern CUE_FILE = Pattern.compile("^\\s*FILE\\s+(?:\"([^\"]*)\"|(\\S+))\\s", Pattern.CASE_INSENSITIVE);
    private static final Set<String> IMAGES = Set.of("chd", "cso", "zso", "pbp", "ecm", "img", "mdf", "nrg");
    private static final Set<String> PACKS = Set.of("7z", "rar");

    static final class Found {
        final File file;
        final String system; // "PS1", "PS2", or "" for one the app cannot open
        final String why; // why it cannot be opened, else ""
        final long bytes;

        Found(File file, String system, String why, long bytes) {
            this.file = file;
            this.system = system;
            this.why = why;
            this.bytes = bytes;
        }
    }

    final List<Found> discs = new ArrayList<>();
    final List<Found> packed = new ArrayList<>();
    volatile int looked; // files so far
    volatile boolean stop;

    void run(List<File> roots) {
        Set<String> seen = new HashSet<>();
        for (File root : roots) {
            walk(root, 0, seen);
        }
        Comparator<Found> byName = Comparator.comparing((Found f) -> f.file.getName().toLowerCase(Locale.ROOT)).thenComparing(f -> f.file.getPath());
        Collections.sort(discs, byName);
        Collections.sort(packed, byName);
    }

    private void walk(File dir, int depth, Set<String> seen) {
        File[] files = dir.listFiles();
        if (files == null || depth > MAX_DEPTH || stop) {
            return;
        }
        try {
            if (!seen.add(dir.getCanonicalPath())) {
                return;
            }
        } catch (IOException e) {
            return;
        }
        // A track is its cue sheet's, not a disc of its own.
        Set<String> tracks = new HashSet<>();
        for (File f : files) {
            if (ending(f).equals("cue") && f.isFile()) {
                for (File t : tracks(f)) {
                    tracks.add(t.getName().toLowerCase(Locale.ROOT));
                }
            }
        }
        for (File f : files) {
            if (stop) {
                return;
            }
            if (f.getName().startsWith(".")) {
                continue;
            }
            if (f.isDirectory()) {
                // Other apps' own files, closed to this one.
                if (!(f.getName().equals("Android") && depth == 0)) {
                    walk(f, depth + 1, seen);
                }
                continue;
            }
            looked++;
            look(f, tracks);
        }
    }

    private void look(File f, Set<String> tracks) {
        String end = ending(f);
        long bytes = f.length();
        switch (end) {
            case "cue": {
                List<File> of = tracks(f);
                if (of.isEmpty()) {
                    return;
                }
                for (File t : of) {
                    if (!t.isFile()) {
                        packed.add(new Found(f, "", "its file " + t.getName() + " is not beside it", bytes));
                        return;
                    }
                    bytes += t.length();
                }
                add(f, of.get(0), bytes);
                return;
            }
            case "iso":
            case "bin":
                if (!tracks.contains(f.getName().toLowerCase(Locale.ROOT))) {
                    add(f, f, bytes);
                }
                return;
            case "zip":
                if (bytes >= PACKED_MIN && zipHoldsDisc(f)) {
                    packed.add(new Found(f, "", "unpack it first", bytes));
                }
                return;
            default:
                if (bytes >= PACKED_MIN && !tracks.contains(f.getName().toLowerCase(Locale.ROOT))) {
                    if (IMAGES.contains(end)) {
                        packed.add(new Found(f, "", "." + end + " cannot be opened yet", bytes));
                    } else if (PACKS.contains(end)) {
                        packed.add(new Found(f, "", "if it is a game, unpack it first", bytes));
                    }
                }
        }
    }

    private void add(File f, File data, long bytes) {
        String system = system(data);
        if (!system.isEmpty()) {
            discs.add(new Found(f, system, "", bytes));
        }
    }

    /** "PS1" or "PS2" by the disc's start file, "" when it has neither. */
    static String system(File data) {
        try (RandomAccessFile in = new RandomAccessFile(data, "r")) {
            // Where a sector's data is: a plain image, or whole CD sectors
            // with their headers, of mode 1 or mode 2.
            for (int[] at : new int[][] {{SECTOR, 0}, {2352, 24}, {2352, 16}}) {
                byte[] volume = sector(in, 16, at);
                if (volume == null || volume[0] != 1 || !text(volume, 1, 5).equals("CD001")) {
                    continue;
                }
                long lba = le32(volume, 156 + 2);
                long size = Math.min(le32(volume, 156 + 10), 64 * SECTOR);
                for (long s = 0; s * SECTOR < size; s++) {
                    byte[] dir = sector(in, lba + s, at);
                    if (dir == null) {
                        return "";
                    }
                    for (int o = 0; o + 33 < SECTOR && dir[o] != 0; o += dir[o] & 0xff) {
                        String name = text(dir, o + 33, Math.min(dir[o + 32] & 0xff, SECTOR - o - 33)).toUpperCase(Locale.ROOT);
                        if (name.startsWith("PSX.EXE")) {
                            return "PS1";
                        }
                        if (name.startsWith("SYSTEM.CNF")) {
                            byte[] cnf = sector(in, le32(dir, o + 2), at);
                            String t = cnf == null ? "" : text(cnf, 0, SECTOR).toUpperCase(Locale.ROOT);
                            return t.contains("BOOT2") ? "PS2" : t.contains("BOOT") ? "PS1" : "";
                        }
                    }
                }
                return "";
            }
        } catch (IOException e) {
            return "";
        }
        return "";
    }

    private static byte[] sector(RandomAccessFile in, long lba, int[] at) throws IOException {
        long from = lba * at[0] + at[1];
        if (from + SECTOR > in.length()) {
            return null;
        }
        byte[] b = new byte[SECTOR];
        in.seek(from);
        in.readFully(b);
        return b;
    }

    private static String text(byte[] b, int from, int n) {
        return new String(b, from, n, StandardCharsets.ISO_8859_1);
    }

    private static long le32(byte[] b, int o) {
        return (b[o] & 0xffL) | (b[o + 1] & 0xffL) << 8 | (b[o + 2] & 0xffL) << 16 | (b[o + 3] & 0xffL) << 24;
    }

    // The files a cue sheet names, beside it.
    private static List<File> tracks(File cue) {
        List<File> of = new ArrayList<>();
        if (cue.length() > 1 << 20) {
            return of;
        }
        try (BufferedReader r = new BufferedReader(new InputStreamReader(new FileInputStream(cue), StandardCharsets.UTF_8))) {
            for (String line; (line = r.readLine()) != null; ) {
                Matcher m = CUE_FILE.matcher(line.replace("\uFEFF", "") + " ");
                if (m.find()) {
                    String name = m.group(1) != null ? m.group(1) : m.group(2);
                    of.add(new File(cue.getParentFile(), new File(name.replace('\\', '/')).getName()));
                }
            }
        } catch (IOException e) {
            of.clear();
        }
        return of;
    }

    private static boolean zipHoldsDisc(File f) {
        try (ZipFile zip = new ZipFile(f)) {
            for (Enumeration<? extends ZipEntry> e = zip.entries(); e.hasMoreElements(); ) {
                ZipEntry z = e.nextElement();
                String end = ending(new File(z.getName()));
                if (end.equals("cue") || z.getSize() >= PACKED_MIN && (end.equals("iso") || end.equals("bin") || IMAGES.contains(end))) {
                    return true;
                }
            }
        } catch (IOException | RuntimeException e) {
            return false;
        }
        return false;
    }

    private static String ending(File f) {
        String name = f.getName();
        int dot = name.lastIndexOf('.');
        return dot < 0 ? "" : name.substring(dot + 1).toLowerCase(Locale.ROOT);
    }
}
