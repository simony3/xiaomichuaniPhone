package org.photoport.sender;

import android.Manifest;
import android.app.*;
import android.content.*;
import android.content.pm.PackageManager;
import android.graphics.*;
import android.os.*;
import android.view.*;
import android.widget.*;
import com.google.zxing.BarcodeFormat;
import com.google.zxing.qrcode.QRCodeWriter;
import java.net.*;
import java.util.*;
import java.util.concurrent.*;

public final class SenderActivity extends Activity {
  private LinearLayout content, albumList;
  private TextView status, link;
  private ImageView qr;
  private Button scan, start, stop;
  private final Set<String> selected = new LinkedHashSet<>();
  private List<MediaLibrary.Entry> entries = Collections.emptyList();
  private final ExecutorService worker = Executors.newSingleThreadExecutor();
  private Future<?> current;
  private volatile int generation;
  private LocalSession session;

  private int dp(int v) {
    return Math.round(v * getResources().getDisplayMetrics().density);
  }

  private TextView label(String text, int size) {
    TextView v = new TextView(this);
    v.setText(text);
    v.setTextSize(size);
    v.setPadding(0, dp(7), 0, dp(7));
    return v;
  }

  private Button action(String text, View.OnClickListener tap) {
    Button v = new Button(this);
    v.setText(text);
    v.setAllCaps(false);
    v.setOnClickListener(tap);
    content.addView(v);
    return v;
  }

  @Override
  public void onCreate(Bundle state) {
    super.onCreate(state);
    getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
    ScrollView scroll = new ScrollView(this);
    content = new LinearLayout(this);
    content.setOrientation(LinearLayout.VERTICAL);
    content.setPadding(dp(22), dp(30), dp(22), dp(24));
    scroll.addView(content);
    setContentView(scroll);
    TextView title = label("发送相册", 30);
    title.setTypeface(Typeface.DEFAULT, Typeface.BOLD);
    content.addView(title);
    status = label("选择允许迁移的普通相册。接收端将在系统图库完成校验后回执。", 16);
    content.addView(status);
    scan = action("读取相册", v -> permissions());
    albumList = new LinearLayout(this);
    albumList.setOrientation(LinearLayout.VERTICAL);
    content.addView(albumList);
    start = action("开始本地分享", v -> share());
    start.setEnabled(false);
    qr = new ImageView(this);
    qr.setContentDescription("供 iPhone 扫描的配对二维码");
    content.addView(qr, new LinearLayout.LayoutParams(-1, dp(240)));
    qr.setVisibility(View.GONE);
    link = label("", 12);
    link.setTextIsSelectable(true);
    content.addView(link);
    link.setVisibility(View.GONE);
    stop = action("停止分享", v -> reset());
    stop.setVisibility(View.GONE);
  }

  private String[] required() {
    ArrayList<String> req = new ArrayList<>();
    if (Build.VERSION.SDK_INT >= 33) {
      req.add(Manifest.permission.READ_MEDIA_IMAGES);
      req.add(Manifest.permission.READ_MEDIA_VIDEO);
    } else req.add(Manifest.permission.READ_EXTERNAL_STORAGE);
    req.add(Manifest.permission.ACCESS_MEDIA_LOCATION);
    return req.toArray(new String[0]);
  }

  private void permissions() {
    for (String p : required())
      if (checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) {
        requestPermissions(required(), 1);
        return;
      }
    scan();
  }

  @Override
  public void onRequestPermissionsResult(int request, String[] permissions, int[] results) {
    super.onRequestPermissionsResult(request, permissions, results);
    if (request != 1) return;
    for (String p : required())
      if (checkSelfPermission(p) != PackageManager.PERMISSION_GRANTED) {
        status.setText("读取完整原件和 GPS 需要照片、视频及媒体位置信息权限。可在系统设置里调整。");
        return;
      }
    scan();
  }

  private void scan() {
    scan.setEnabled(false);
    status.setText("正在读取媒体清单…");
    current =
        worker.submit(
            () -> {
              try {
                List<MediaLibrary.Entry> list = MediaLibrary.scan(getContentResolver());
                runOnUiThread(
                    () -> {
                      entries = list;
                      albumList.removeAllViews();
                      selected.clear();
                      Map<String, Integer> groups = new TreeMap<>();
                      for (var e : list) groups.merge(e.album(), 1, Integer::sum);
                      for (var group : groups.entrySet()) {
                        String path = group.getKey();
                        CheckBox box = new CheckBox(this);
                        box.setText(path + "  ·  " + group.getValue());
                        box.setChecked(true);
                        selected.add(path);
                        box.setOnCheckedChangeListener(
                            (button, on) -> {
                              if (on) selected.add(path);
                              else selected.remove(path);
                              start.setEnabled(!selected.isEmpty());
                            });
                        albumList.addView(box);
                      }
                      status.setText(list.size() + " 项，" + groups.size() + " 个相册");
                      scan.setEnabled(true);
                      start.setEnabled(!selected.isEmpty());
                    });
              } catch (Exception e) {
                runOnUiThread(
                    () -> {
                      status.setText(e.getMessage());
                      scan.setEnabled(true);
                    });
              }
            });
  }

  private String address() throws SocketException {
    String fallback = null;
    for (var ni : Collections.list(NetworkInterface.getNetworkInterfaces())) {
      if (!ni.isUp() || ni.isLoopback()) continue;
      for (var ip : Collections.list(ni.getInetAddresses()))
        if (ip instanceof Inet4Address && ip.isSiteLocalAddress()) {
          if (ni.getName().startsWith("wlan") || ni.getName().startsWith("ap"))
            return ip.getHostAddress();
          if (fallback == null) fallback = ip.getHostAddress();
        }
    }
    if (fallback != null) return fallback;
    throw new IllegalStateException("请连接同一个 Wi-Fi 或本地热点");
  }

  private void share() {
    if (selected.isEmpty()) return;
    final int job = ++generation;
    Set<String> choice = new HashSet<>(selected);
    scan.setEnabled(false);
    start.setEnabled(false);
    albumList.setVisibility(View.GONE);
    stop.setVisibility(View.VISIBLE);
    status.setText("正在校验原件…");
    current =
        worker.submit(
            () -> {
              LocalSession opened = null;
              try {
                List<MediaLibrary.Shared> items = new ArrayList<>();
                org.json.JSONArray unavailable = new org.json.JSONArray();
                for (var e : entries)
                  if (choice.contains(e.album())) {
                    try {
                      items.add(MediaLibrary.hash(getContentResolver(), e));
                    } catch (java.io.IOException issue) {
                      if (Thread.currentThread().isInterrupted()) throw issue;
                      unavailable.put(
                          new org.json.JSONObject()
                              .put("path", e.path())
                              .put("reason", issue.getLocalizedMessage()));
                      continue;
                    }
                    int n = items.size();
                    if (n % 32 == 0)
                      runOnUiThread(
                          () -> {
                            if (generation == job) status.setText("已读取并校验 " + n + " 项");
                          });
                  }
                if (items.isEmpty()) throw new java.io.IOException("所选相册没有可读取的原件");
                opened =
                    new LocalSession(
                        getContentResolver(),
                        items,
                        unavailable,
                        n ->
                            runOnUiThread(
                                () -> {
                                  if (generation == job)
                                    status.setText(
                                        "iPhone 图库已校验 " + n + " / " + items.size() + " 项");
                                }));
                String invite = opened.start(address());
                var matrix = new QRCodeWriter().encode(invite, BarcodeFormat.QR_CODE, 420, 420);
                int[] raw = new int[420 * 420];
                for (int y = 0; y < 420; y++)
                  for (int x = 0; x < 420; x++)
                    raw[y * 420 + x] = matrix.get(x, y) ? Color.BLACK : Color.WHITE;
                Bitmap bitmap = Bitmap.createBitmap(raw, 420, 420, Bitmap.Config.ARGB_8888);
                final LocalSession ready = opened;
                runOnUiThread(
                    () -> {
                      if (job != generation || isFinishing()) {
                        ready.close();
                        return;
                      }
                      session = ready;
                      status.setText(
                          "用 iPhone 扫码接收 "
                              + items.size()
                              + " 项。"
                              + (unavailable.length() > 0
                                  ? "另有 " + unavailable.length() + " 个原件无法读取。"
                                  : ""));
                      qr.setImageBitmap(bitmap);
                      qr.setVisibility(View.VISIBLE);
                      link.setText(invite);
                      link.setVisibility(View.VISIBLE);
                    });
              } catch (Exception e) {
                if (opened != null) opened.close();
                runOnUiThread(
                    () -> {
                      if (job == generation) {
                        reset();
                        status.setText("分享失败：" + e.getMessage());
                      }
                    });
              }
            });
  }

  private void reset() {
    generation++;
    if (current != null) current.cancel(true);
    if (session != null) {
      session.close();
      session = null;
    }
    qr.setVisibility(View.GONE);
    link.setText("");
    link.setVisibility(View.GONE);
    stop.setVisibility(View.GONE);
    albumList.setVisibility(View.VISIBLE);
    scan.setEnabled(true);
    start.setEnabled(!selected.isEmpty());
    status.setText("本地分享已停止。");
  }

  @Override
  public void onDestroy() {
    reset();
    worker.shutdownNow();
    super.onDestroy();
  }
}
