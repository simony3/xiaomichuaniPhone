package org.photoport.sender;

import android.content.ContentResolver;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;
import android.util.Base64;
import java.io.*;
import java.math.BigInteger;
import java.net.*;
import java.nio.charset.StandardCharsets;
import java.security.*;
import java.security.cert.Certificate;
import java.security.spec.ECGenParameterSpec;
import java.util.*;
import java.util.concurrent.*;
import javax.net.ssl.*;
import javax.security.auth.x500.X500Principal;
import org.json.JSONArray;
import org.json.JSONObject;

final class LocalSession implements AutoCloseable {
  interface Update {
    void received(int count);
  }

  private final String alias = "photoport-" + UUID.randomUUID();
  private final Map<String, MediaLibrary.Shared> media = new LinkedHashMap<>();
  private final Set<String> received = ConcurrentHashMap.newKeySet();
  private final ContentResolver resolver;
  private final Update update;
  private final JSONArray unavailable;
  private SSLServerSocket server;
  private final ThreadPoolExecutor clients =
      new ThreadPoolExecutor(
          1,
          4,
          10,
          TimeUnit.SECONDS,
          new ArrayBlockingQueue<>(8),
          new ThreadPoolExecutor.AbortPolicy());
  private final Set<Socket> sockets = ConcurrentHashMap.newKeySet();
  private String token;
  private byte[] manifest;
  private volatile boolean closed;

  LocalSession(
      ContentResolver resolver,
      List<MediaLibrary.Shared> items,
      JSONArray unavailable,
      Update update) {
    this.resolver = resolver;
    this.update = update;
    this.unavailable = unavailable;
    for (var item : items) media.put(item.id(), item);
  }

  String start(String address) throws Exception {
    byte[] secret = new byte[24];
    new SecureRandom().nextBytes(secret);
    token = Base64.encodeToString(secret, Base64.URL_SAFE | Base64.NO_WRAP | Base64.NO_PADDING);
    var generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore");
    generator.initialize(
        new KeyGenParameterSpec.Builder(
                alias, KeyProperties.PURPOSE_SIGN | KeyProperties.PURPOSE_VERIFY)
            .setAlgorithmParameterSpec(new ECGenParameterSpec("secp256r1"))
            // Android TLS signs an already-hashed ECDSA handshake transcript.
            .setDigests(
                KeyProperties.DIGEST_NONE,
                KeyProperties.DIGEST_SHA256,
                KeyProperties.DIGEST_SHA384,
                KeyProperties.DIGEST_SHA512)
            .setCertificateSubject(new X500Principal("CN=PhotoPort local session"))
            .setCertificateSerialNumber(new BigInteger(120, new SecureRandom()).add(BigInteger.ONE))
            .setCertificateNotBefore(new Date(System.currentTimeMillis() - 60000))
            .setCertificateNotAfter(new Date(System.currentTimeMillis() + 86400000))
            .build());
    generator.generateKeyPair();
    KeyStore store = KeyStore.getInstance("AndroidKeyStore");
    store.load(null);
    Certificate cert = store.getCertificate(alias);
    var key = (PrivateKey) store.getKey(alias, null);
    var km =
        new X509ExtendedKeyManager() {
          public String[] getClientAliases(String k, Principal[] p) {
            return null;
          }

          public String chooseClientAlias(String[] k, Principal[] p, Socket s) {
            return null;
          }

          public String[] getServerAliases(String k, Principal[] p) {
            return k.equals("EC") ? new String[] {alias} : null;
          }

          public String chooseServerAlias(String k, Principal[] p, Socket s) {
            return k.equals("EC") ? alias : null;
          }

          public java.security.cert.X509Certificate[] getCertificateChain(String a) {
            return alias.equals(a)
                ? new java.security.cert.X509Certificate[] {
                  (java.security.cert.X509Certificate) cert
                }
                : null;
          }

          public PrivateKey getPrivateKey(String a) {
            return alias.equals(a) ? key : null;
          }
        };
    SSLContext tls = SSLContext.getInstance("TLS");
    tls.init(new KeyManager[] {km}, null, new SecureRandom());
    server = (SSLServerSocket) tls.getServerSocketFactory().createServerSocket(0, 8);
    server.setEnabledProtocols(new String[] {"TLSv1.3", "TLSv1.2"});
    var list = new JSONArray();
    for (var file : media.values()) list.put(file.json());
    manifest =
        new JSONObject()
            .put("version", 1)
            .put("items", list)
            .put("unavailable", unavailable)
            .toString()
            .getBytes(StandardCharsets.UTF_8);
    String pin = MediaLibrary.hex(MessageDigest.getInstance("SHA-256").digest(cert.getEncoded()));
    new Thread(this::accept, "PhotoPort listener").start();
    return "photoport://" + address + ":" + server.getLocalPort() + "/#" + pin + "." + token;
  }

  private void accept() {
    while (!closed)
      try {
        Socket sock = server.accept();
        InetAddress peer = sock.getInetAddress();
        if (!peer.isSiteLocalAddress() && !peer.isLoopbackAddress() && !peer.isLinkLocalAddress()) {
          sock.close();
          continue;
        }
        sockets.add(sock);
        sock.setSoTimeout(15000);
        try {
          clients.execute(
              () -> {
                try (sock) {
                  serve(sock);
                } catch (Exception ignored) {
                  /* Closed connections resume at the next requested byte. */
                } finally {
                  sockets.remove(sock);
                }
              });
        } catch (RejectedExecutionException e) {
          sockets.remove(sock);
          sock.close();
        }
      } catch (IOException e) {
        if (closed) return;
      }
  }

  private static String line(InputStream input) throws IOException {
    ByteArrayOutputStream b = new ByteArrayOutputStream();
    while (b.size() < 4096) {
      int c = input.read();
      if (c < 0) throw new EOFException();
      if (c == 10) return b.toString("US-ASCII").trim();
      b.write(c);
    }
    throw new IOException("Header too long");
  }

  private static void headers(OutputStream out, int code, String status, long size, String extra)
      throws IOException {
    out.write(
        ("HTTP/1.1 "
                + code
                + " "
                + status
                + "\r\nContent-Length: "
                + size
                + "\r\nConnection: close\r\nCache-Control: no-store\r\n"
                + extra
                + "\r\n")
            .getBytes(StandardCharsets.US_ASCII));
  }

  private void serve(Socket socket) throws Exception {
    InputStream in = new BufferedInputStream(socket.getInputStream());
    OutputStream out = new BufferedOutputStream(socket.getOutputStream());
    String[] req = line(in).split(" ");
    if (req.length != 3) return;
    Map<String, String> fields = new HashMap<>();
    for (int i = 0; i < 32; i++) {
      String s = line(in);
      if (s.isEmpty()) break;
      int k = s.indexOf(':');
      if (k <= 0 || i == 31) return;
      fields.put(s.substring(0, k).toLowerCase(Locale.ROOT), s.substring(k + 1).trim());
    }
    String auth = fields.getOrDefault("authorization", "");
    if (!MessageDigest.isEqual(
        ("Bearer " + token).getBytes(StandardCharsets.US_ASCII),
        auth.getBytes(StandardCharsets.US_ASCII))) {
      headers(out, 403, "Forbidden", 0, "");
      out.flush();
      return;
    }
    if (req[0].equals("GET") && req[1].equals("/v1/manifest")) {
      headers(out, 200, "OK", manifest.length, "Content-Type: application/json\r\n");
      out.write(manifest);
    } else if (req[0].equals("GET")
        && req[1].startsWith("/v1/media/")
        && media.containsKey(req[1].substring(10))) {
      var file = media.get(req[1].substring(10));
      long size = file.entry().size();
      var match =
          java.util.regex.Pattern.compile("bytes=(\\d+)-(\\d+)")
              .matcher(fields.getOrDefault("range", ""));
      if (!match.matches()) {
        headers(out, 416, "Range Required", 0, "");
        out.flush();
        return;
      }
      long start = Long.parseLong(match.group(1)), end = Long.parseLong(match.group(2));
      if (start > end || end >= size || end - start >= 4L * 1024 * 1024) {
        headers(out, 416, "Invalid Range", 0, "");
        out.flush();
        return;
      }
      try (InputStream source = MediaLibrary.open(resolver, file.entry())) {
        for (long left = start; left > 0; ) {
          long skipped = source.skip(left);
          if (skipped > 0) left -= skipped;
          else if (source.read() < 0) throw new EOFException();
          else left--;
        }
        headers(
            out,
            206,
            "Partial Content",
            end - start + 1,
            "Content-Range: bytes "
                + start
                + "-"
                + end
                + "/"
                + size
                + "\r\nETag: \""
                + file.hash()
                + "\"\r\n");
        byte[] buf = new byte[65536];
        for (long left = end - start + 1; left > 0; ) {
          int n = source.read(buf, 0, (int) Math.min(left, buf.length));
          if (n < 0) throw new EOFException();
          out.write(buf, 0, n);
          left -= n;
        }
      }
    } else if (req[0].equals("POST")
        && req[1].startsWith("/v1/verified/")
        && media.containsKey(req[1].substring(13))) {
      received.add(req[1].substring(13));
      update.received(received.size());
      headers(out, 204, "No Content", 0, "");
    } else headers(out, 404, "Not Found", 0, "");
    out.flush();
  }

  @Override
  public void close() {
    closed = true;
    if (server != null)
      try {
        server.close();
      } catch (IOException ignored) {
      }
    for (Socket s : sockets)
      try {
        s.close();
      } catch (IOException ignored) {
      }
    clients.shutdownNow();
    try {
      KeyStore ks = KeyStore.getInstance("AndroidKeyStore");
      ks.load(null);
      ks.deleteEntry(alias);
    } catch (Exception ignored) {
    }
  }
}
