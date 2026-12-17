// OTA manifest reflector for SideBot.ipa — a Cloudflare Worker (free plan is enough).
//
// iOS's system installer (itms-services://?action=download-manifest&url=…) accepts only an HTTPS manifest with a
// trusted certificate, while the signed .ipa can stay on the phone's loopback HTTP server. This Worker serves that
// manifest: it turns the query parameters into the OTA plist and stores nothing. The .ipa never passes through it.
//
// Deploy:
//   npm i -g wrangler && wrangler login
//   wrangler deploy ota-reflector-worker.js --name sidebot-ota --compatibility-date 2026-01-01
//   → https://sidebot-ota.<your-subdomain>.workers.dev
// Then paste that URL in SideBot → Налаштування → «Встановлення без VPN» (or send
//   /miniapp-api/action {"action":"ota_config","reflector":"https://sidebot-ota.<…>.workers.dev"}
// ). The app calls it as:
//   https://sidebot-ota.<…>.workers.dev?ipa=http%3A%2F%2F127.0.0.1%3A8080%2Fota%2F<id>.ipa&bundle=<id>&name=<title>&version=<version>
//
// A Vercel equivalent is the same handler: `export default function handler(req, res)` reading `req.query`
// (ipa, bundle, name, version) and sending the same XML with `res.setHeader("content-type", "application/xml")`.

const esc = (value) => String(value ?? "").replace(/[<>&'"]/g, (c) => ({
  "<": "&lt;", ">": "&gt;", "&": "&amp;", "'": "&apos;", '"': "&quot;",
}[c]));

export default {
  async fetch(request) {
    const url = new URL(request.url);
    const ipa = url.searchParams.get("ipa");
    const bundle = url.searchParams.get("bundle");
    if (!ipa || !bundle) {
      return new Response("ipa and bundle query parameters are required\n", { status: 400 });
    }
    if (!/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?\//.test(ipa)) {
      // Only loopback packages: this reflector is for the phone's own local server, not a public file host.
      return new Response("ipa must point at the phone's loopback server\n", { status: 400 });
    }
    const name = url.searchParams.get("name") || bundle;
    const version = url.searchParams.get("version") || "1.0";
    const xml = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key>
          <string>software-package</string>
          <key>url</key>
          <string>${esc(ipa)}</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key>
        <string>${esc(bundle)}</string>
        <key>bundle-version</key>
        <string>${esc(version)}</string>
        <key>kind</key>
        <string>software</string>
        <key>title</key>
        <string>${esc(name)}</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>
`;
    return new Response(xml, {
      headers: {
        "content-type": "application/xml; charset=utf-8",
        "cache-control": "no-store",
        "access-control-allow-origin": "*",
      },
    });
  },
};
