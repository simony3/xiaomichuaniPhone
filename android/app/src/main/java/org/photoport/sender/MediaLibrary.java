package org.photoport.sender;

import android.content.ContentResolver;
import android.content.ContentUris;
import android.database.Cursor;
import android.net.Uri;
import android.provider.MediaStore;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import org.json.JSONObject;

final class MediaLibrary {
  record Entry(
      Uri uri,
      String path,
      String album,
      String name,
      String kind,
      long size,
      long taken,
      boolean favorite,
      long generation) {}

  record Shared(Entry entry, String id, String hash) {
    JSONObject json() throws Exception {
      return new JSONObject()
          .put("id", id)
          .put("path", entry.path())
          .put("album", entry.album())
          .put("name", entry.name())
          .put("kind", entry.kind())
          .put("size", entry.size())
          .put("takenMs", entry.taken())
          .put("favorite", entry.favorite())
          .put("sha256", hash);
    }
  }

  static String hex(byte[] bytes) {
    char[] digits = "0123456789abcdef".toCharArray(), out = new char[bytes.length * 2];
    for (int i = 0; i < bytes.length; i++) {
      int b = bytes[i] & 255;
      out[2 * i] = digits[b >> 4];
      out[2 * i + 1] = digits[b & 15];
    }
    return new String(out);
  }

  static boolean ordinary(String path) {
    for (String part : path.split("/")) {
      String n = part.toLowerCase(Locale.ROOT);
      if (n.startsWith(".") || n.equals("secretalbum") || n.equals("privatealbum")) return false;
    }
    return true;
  }

  static List<Entry> scan(ContentResolver resolver) throws IOException {
    List<Entry> items = new ArrayList<>();
    for (boolean video : new boolean[] {false, true}) {
      Uri table =
          video
              ? MediaStore.Video.Media.EXTERNAL_CONTENT_URI
              : MediaStore.Images.Media.EXTERNAL_CONTENT_URI;
      String[] fields = {
        "_id",
        "relative_path",
        "_display_name",
        "_size",
        "datetaken",
        "is_favorite",
        "generation_modified"
      };
      try (Cursor c =
          resolver.query(table, fields, "is_pending=0 AND is_trashed=0", null, "_id ASC")) {
        if (c == null) throw new IOException("无法读取安卓媒体索引");
        while (c.moveToNext()) {
          String folder = c.getString(1), name = c.getString(2);
          if (folder == null || name == null || name.contains("/") || !ordinary(folder + name))
            continue;
          String album = folder.replaceFirst("/+$", "");
          items.add(
              new Entry(
                  ContentUris.withAppendedId(table, c.getLong(0)),
                  folder + name,
                  album,
                  name,
                  video ? "video" : "photo",
                  c.getLong(3),
                  c.getLong(4),
                  c.getInt(5) != 0,
                  c.getLong(6)));
        }
      }
    }
    return items;
  }

  static InputStream open(ContentResolver resolver, Entry file) throws IOException {
    InputStream in = resolver.openInputStream(MediaStore.setRequireOriginal(file.uri()));
    if (in == null) throw new IOException("原件不可读取：" + file.name());
    return in;
  }

  static Shared hash(ContentResolver resolver, Entry file) throws Exception {
    MessageDigest h = MessageDigest.getInstance("SHA-256");
    long size = 0;
    try (InputStream in = open(resolver, file)) {
      byte[] buffer = new byte[1024 * 1024];
      for (int n; (n = in.read(buffer)) != -1; ) {
        if (Thread.currentThread().isInterrupted()) throw new IOException("已停止");
        size += n;
        h.update(buffer, 0, n);
      }
    }
    if (size != file.size()) throw new IOException("扫描后原件大小发生变化：" + file.name());
    String sha = hex(h.digest());
    String id = hex(h.digest((file.path() + "\u0000" + sha).getBytes(StandardCharsets.UTF_8)));
    return new Shared(file, id, sha);
  }
}
