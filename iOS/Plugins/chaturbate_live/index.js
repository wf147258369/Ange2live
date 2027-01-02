(function () {
  "use strict";
  var PLUGIN_ID = "chaturbate_live";
  var LIVE_TYPE = "custom_chaturbate_live";
  var BASE = "https://chaturbateme.com";
  var OFFICIAL = "https://chaturbate.com";
  var UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
  var CATEGORIES = [
    ["all", "全部"], ["female", "女性"], ["male", "男性"], ["couple", "情侣"],
    ["trans", "跨性别"], ["asian", "亚洲"], ["bigboobs", "巨乳"],
    ["lovense", "Lovense"], ["new", "新人"], ["milf", "熟女"]
  ];
  var ALLOWED = { "chaturbate.com": true, "www.chaturbate.com": true, "chaturbateme.com": true, "www.chaturbateme.com": true };
  var RESERVED = { "zh": true, "stream": true, "api": true, "login": true, "signup": true, "tags": true, "female-cams": true, "male-cams": true, "couple-cams": true, "trans-cams": true };

  function asObject(v) { return v && typeof v === "object" ? v : {}; }
  function asString(v) {
    if (typeof v === "string") return v;
    if (typeof v === "number" && isFinite(v)) return String(v);
    return "";
  }
  function firstNonEmpty(list) {
    for (var i = 0; i < list.length; i += 1) {
      var s = asString(list[i]).trim();
      if (s) return s;
    }
    return "";
  }
  function positiveInt(value, fallback, maxVal) {
    var n = fallback;
    if (typeof value === "number" && value > 0 && Math.floor(value) === value) n = value;
    else if (typeof value === "string" && /^\d+$/.test(value.trim())) n = Number(value.trim());
    if (!n || n < 1) n = fallback;
    return maxVal && n > maxVal ? maxVal : n;
  }
  function sanitizeContext(context) {
    var out = {};
    if (!context || typeof context !== "object") return out;
    var secretRe = /cookie|token|authorization|secret|qrcode|captcha|verifycode/i;
    var keys = Object.keys(context);
    for (var i = 0; i < keys.length; i += 1) {
      var key = keys[i];
      if (secretRe.test(key)) continue;
      var val = context[key];
      if (val === null || typeof val === "undefined") continue;
      var str = typeof val === "string" ? val : String(val);
      if (str !== "") out[key] = str;
    }
    return out;
  }
  function raiseError(code, message, context) {
    var errCode = asString(code).trim() || "UNKNOWN";
    var ctx = sanitizeContext(context);
    var host = globalThis.Host;
    if (host && typeof host.raise === "function") host.raise(errCode, message, ctx);
    throw new Error("LP_PLUGIN_ERROR:" + JSON.stringify({ code: errCode, message: message, context: ctx }));
  }
  function normalizeHttps(raw) {
    var s = asString(raw).trim();
    if (!s) return "";
    if (s.indexOf("//") === 0) return "https:" + s;
    if (/^http:\/\//i.test(s)) return "https://" + s.slice(7);
    return s;
  }
  function validName(name) {
    return /^[A-Za-z0-9_\-\.]{2,}$/.test(name) && !RESERVED[name.toLowerCase()] && name.toLowerCase().indexOf("chaturbate_") !== 0;
  }

  async function requestText(apiName, url, accept, extraHeaders) {
    var host = globalThis.Host;
    if (!host || !host.http || typeof host.http.request !== "function") {
      raiseError("UNSUPPORTED", "宿主缺少网络请求能力", { api: apiName });
    }
    var resp;
    try {
      resp = await host.http.request({
        platformId: PLUGIN_ID,
        authMode: (url.indexOf("://chaturbate.com/") >= 0 || url.indexOf("://www.chaturbate.com/") >= 0) ? "platform_cookie" : "none",
        request: {
          url: url,
          method: "GET",
          headers: (function () {
            var h = {
              "User-Agent": UA,
              "Accept": accept || "application/json",
              "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.6",
              "Referer": BASE + "/zh",
              "Cookie": "age_verified=1; adult=1"
            };
            if (extraHeaders) {
              var ks = Object.keys(extraHeaders);
              for (var i = 0; i < ks.length; i += 1) h[ks[i]] = extraHeaders[ks[i]];
            }
            return h;
          })(),
          timeout: 8
        }
      });
    } catch (err) {
      var msg = asString(err && err.message ? err.message : err);
      var isTimeout = /timeout|timed out/i.test(msg);
      raiseError(isTimeout ? "TIMEOUT" : "NETWORK", isTimeout ? "上游请求超时，请稍后重试" : "网络请求失败，请检查网络后重试", { api: apiName });
    }
    var status = Number(resp && (resp.status || resp.statusCode || 0));
    if (status === 403) raiseError("BLOCKED", "平台暂时限制访问，请稍后重试", { api: apiName, httpStatus: "403" });
    if (status === 429) raiseError("RATE_LIMITED", "请求过于频繁，请稍后再试", { api: apiName, httpStatus: "429" });
    if (status < 200 || status >= 300) {
      raiseError("UPSTREAM", "平台接口返回异常状态", { api: apiName, httpStatus: status ? String(status) : "0" });
    }
    return asString(resp && (resp.bodyText || resp.body || ""));
  }

  async function fetchStreams(pages, startOffset) {
    var out = [];
    var seen = {};
    for (var i = 0; i < pages; i += 1) {
      var offset = startOffset + i * 100;
      var text = await requestText("streams_list", BASE + "/api/streams?offset=" + offset + "&limit=100", "application/json");
      var json;
      try { json = JSON.parse(text); } catch (e) {
        raiseError("PARSE", "平台返回数据无法解析", { api: "streams_list" });
      }
      var streams = json && json.data && json.data.streams;
      if (!streams || typeof streams.length !== "number") {
        raiseError("INVALID_RESPONSE", "平台返回结构异常", { api: "streams_list" });
      }
      for (var j = 0; j < streams.length; j += 1) {
        var item = streams[j];
        if (!item || item.platform !== "chaturbate") continue;
        var streamer = asObject(item.streamer);
        var name = asString(streamer.name).trim();
        if (!validName(name)) continue;
        var key = name.toLowerCase();
        if (seen[key]) continue;
        seen[key] = true;
        var cat = asObject(item.category);
        var tags = [];
        if (item.tags && typeof item.tags.length === "number") {
          for (var t = 0; t < item.tags.length; t += 1) tags.push(asString(item.tags[t]).toLowerCase());
        }
        out.push({
          name: name,
          title: asString(item.title),
          category: asString(cat.slug).toLowerCase(),
          viewers: typeof item.viewers === "number" ? item.viewers : 0,
          thumb: asString(item.thumbnail),
          avatar: asString(streamer.avatar),
          m3u8: asString(asObject(item.urls).m3u8),
          tags: tags,
          language: asString(item.language)
        });
      }
      if (streams.length === 0) break;
    }
    return out;
  }

  function toLiveModel(r) {
    return {
      userName: r.name,
      roomTitle: r.title || r.name,
      roomCover: normalizeHttps(r.thumb),
      userHeadImg: normalizeHttps(r.avatar || r.thumb),
      liveType: LIVE_TYPE,
      liveState: "1",
      userId: r.name,
      roomId: r.name,
      liveWatchedCount: String(r.viewers || 0),
      biz: ""
    };
  }
  function syntheticModel(name) {
    // Favorites refresh uses getRoomDetail, not getLiveState.
    // Hardcoding liveState "1" here kept offline favorites
    // showing 正在直播 forever (主人 139包仍不行).
    var m = toLiveModel({ name: name, title: name, thumb: "", avatar: "", viewers: 0 });
    m.liveState = "0";
    return m;
  }
  function matchesCategory(r, cateId) {
    if (!cateId || cateId === "all") return true;
    if (r.category === cateId) return true;
    for (var i = 0; i < r.tags.length; i += 1) if (r.tags[i] === cateId) return true;
    return false;
  }

  function cleanHtml(html) {
    return html.split("\\/").join("/")
      .split("\\u0026").join("&").split("\\u002D").join("-").split("\\u002d").join("-")
      .split("\\u003D").join("=").split("\\u003d").join("=")
      .split("\\u0022").join('"').split("&amp;").join("&").split("&quot;").join('"');
  }
  function pickM3u8(html, roomId) {
    var clean = cleanHtml(html);
    var re = /https:\/\/[^\s"'<>]+\.m3u8[^\s"'<>]*/g;
    var urls = [];
    var m;
    while ((m = re.exec(clean)) !== null) urls.push(m[0].replace(/[\\,]+$/, ""));
    if (!urls.length) return "";
    urls.sort(function (a, b) {
      function score(u) {
        var v = 0;
        if (u.indexOf("llhls") !== -1) v += 10;
        if (u.indexOf("mmcdn") !== -1) v += 5;
        if (u.toLowerCase().indexOf(roomId.toLowerCase()) !== -1) v += 3;
        if (u.indexOf("preview") !== -1 || u.indexOf("thumb") !== -1) v -= 10;
        return v;
      }
      return score(b) - score(a);
    });
    return urls[0];
  }
  async function extractViaAjax(roomId) {
    // yt-dlp route: POST get_edge_hls_url_ajax mints a master token
    // bound to THIS device's IP/session. Verified 2027-01-02: the
    // minted llhls master fetches 200 exactly once (second fetch
    // 403 "w3: session_duplicated"), variant/audio playlists then
    // fetch repeatedly with session= params. A master extracted by
    // a third-party site (chaturbateme page) is bound to that
    // server and always 403s here ("w3: claims_denied", verified),
    // so that fallback is removed -- it could never play.
    var host = globalThis.Host;
    if (!host || !host.http || typeof host.http.request !== "function") return "";
    var resp = await host.http.request({
      platformId: PLUGIN_ID,
      authMode: "platform_cookie",
      request: {
        url: OFFICIAL + "/get_edge_hls_url_ajax/",
        method: "POST",
        headers: {
          "User-Agent": UA,
          "Accept": "application/json",
          "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.6",
          "Referer": OFFICIAL + "/" + roomId + "/",
          "Origin": OFFICIAL,
          "X-Requested-With": "XMLHttpRequest",
          "Content-Type": "application/x-www-form-urlencoded"
        },
        body: "room_slug=" + encodeURIComponent(roomId),
        timeout: 8
      }
    });
    var status = Number(resp && (resp.status || resp.statusCode || 0));
    if (status < 200 || status >= 300) return "";
    var json;
    try { json = JSON.parse(asString(resp && (resp.bodyText || resp.body || ""))); } catch (e) { return ""; }
    var url = asString(json && json.url).trim();
    if (url && url.indexOf(".m3u8") !== -1) return url;
    var roomStatus = asString(json && json.room_status).toLowerCase();
    if (roomStatus === "private") {
      raiseError("NOT_LIVE", "她在私密秀里，暂时看不了", { api: "playback", roomId: roomId, reason: "private_show" });
    }
    return "";
  }
  async function extractM3u8(roomId) {
    try {
      var ajaxUrl = await extractViaAjax(roomId);
      if (ajaxUrl) return ajaxUrl;
    } catch (e) {
      if (e && /NOT_LIVE|private_show/.test(asString(e.message))) throw e;
    }
    // Fallback: official room page scraped on this device (token
    // still bound to this IP). No third-party-site extraction.
    var officialHtml = await requestText("official_room_page",
      OFFICIAL + "/" + encodeURIComponent(roomId) + "/", "text/html,application/xhtml+xml",
      { "Referer": OFFICIAL + "/" });
    var officialUrl = pickM3u8(officialHtml, roomId);
    if (officialUrl) return officialUrl;
    var lowerO = officialHtml.toLowerCase();
    if (lowerO.indexOf("private show") !== -1) {
      raiseError("NOT_LIVE", "她在私密秀里，暂时看不了", { api: "playback", roomId: roomId, reason: "private_show" });
    }
    raiseError("NOT_LIVE", "她没开播", { api: "playback", roomId: roomId });
  }

  function parseAllowedShareUrl(rawUrl) {
    var text = asString(rawUrl).trim();
    if (!text) return null;
    if (/^(?:javascript|vbscript|data|file|blob):/i.test(text)) return null;
    var stripped = text.replace(/[?#].*$/, "");
    var m = stripped.match(/^(https?):\/\/([^/?#]+)(\/.*)?$/i);
    if (!m) return null;
    var scheme = m[1].toLowerCase();
    var authority = m[2];
    if (authority.indexOf("@") !== -1 || authority.indexOf("\\") !== -1) return null;
    var hostMatch = authority.match(/^([^:\[\]]+)(?::(\d+))?$/);
    if (!hostMatch) return null;
    var host = hostMatch[1].toLowerCase();
    var port = hostMatch[2] || "";
    if (port && !((scheme === "https" && port === "443") || (scheme === "http" && port === "80"))) return null;
    if (!ALLOWED[host]) return null;
    return { host: host, path: m[3] || "/" };
  }

  function resolveUrl(base, rel) {
    var r = asString(rel).trim();
    if (!r) return "";
    if (/^https?:\/\//i.test(r)) return r;
    var m = asString(base).match(/^(https?):\/\/([^/?#]+)([^?#]*)(\?[^#]*)?(#.*)?$/i);
    if (!m) return r;
    var scheme = m[1].toLowerCase(), authority = m[2], basePath = m[3] || "/";
    if (r.indexOf("//") === 0) return scheme + ":" + r;
    var query = "";
    var qi = r.indexOf("?");
    if (qi !== -1) { query = r.slice(qi); r = r.slice(0, qi); }
    var hi = r.indexOf("#");
    if (hi !== -1) r = r.slice(0, hi);
    var path;
    if (r.indexOf("/") === 0) path = r;
    else if (!r) path = basePath;
    else {
      var dir = basePath.slice(0, basePath.lastIndexOf("/") + 1) || "/";
      path = dir + r;
    }
    var segs = path.split("/"), out = [];
    for (var i = 0; i < segs.length; i += 1) {
      var s = segs[i];
      if (s === "." ) continue;
      if (s === "..") { if (out.length > 1) out.pop(); continue; }
      out.push(s);
    }
    var norm = out.join("/");
    if (norm.indexOf("/") !== 0) norm = "/" + norm;
    return scheme + "://" + authority + norm + query;
  }
  function parseVariants(masterUrl, text) {
    var lines = asString(text).split(/\r?\n/);
    var variants = [], pending = null;
    for (var i = 0; i < lines.length; i += 1) {
      var line = lines[i].trim();
      if (line.indexOf("#EXT-X-STREAM-INF") === 0) {
        var bw = line.match(/BANDWIDTH=(\d+)/);
        var res = line.match(/RESOLUTION=(\d+)x(\d+)/i);
        pending = { bandwidth: bw ? Number(bw[1]) : 0, width: res ? Number(res[1]) : 0, height: res ? Number(res[2]) : 0 };
      } else if (line && line.indexOf("#") !== 0 && pending) {
        pending.url = resolveUrl(masterUrl, line);
        if (pending.url) variants.push(pending);
        pending = null;
      }
    }
    variants.sort(function (a, b) { return (b.height - a.height) || (b.bandwidth - a.bandwidth); });
    var seen = {}, out = [];
    for (var j = 0; j < variants.length; j += 1) {
      var v = variants[j];
      var key = v.url;
      if (seen[key] || v.url === masterUrl) continue;
      seen[key] = true;
      out.push(v);
    }
    return out;
  }
  async function buildQualitys(roomId, masterUrl, headers) {
    // Do NOT fetch the master playlist here to enumerate variants: the
    // llhls master URL is single-use. A plugin-side fetch consumes the
    // session and the player's own fetch then fails with
    // "403 w3: session_duplicated" (verified 2027-01-01), leaving the
    // room stuck on the connecting cover. Hand the untouched master to
    // AVPlayer; it does ABR across renditions and picks the audio group.
    return [{
      roomId: roomId, title: "原画", qn: 10000, url: masterUrl,
      liveCodeType: "m3u8", liveType: LIVE_TYPE, userAgent: UA, headers: headers
    }];
  }

  var plugin = {
    apiVersion: 1,

    async getCategories() {
      var sub = [];
      for (var i = 0; i < CATEGORIES.length; i += 1) {
        sub.push({ id: CATEGORIES[i][0], parentId: "all", title: CATEGORIES[i][1], icon: "", biz: "" });
      }
      return [{ id: "all", title: "CB直播", icon: "", biz: "", subList: sub }];
    },

    async getRooms(payload) {
      var p = asObject(payload);
      var cateId = asString(p.id).trim() || "all";
      var page = positiveInt(p.page, 1, 100);
      var pageSize = positiveInt(p.pageSize, 20, 100);
      var all;
      if (cateId === "all") {
        all = await fetchStreams(2, (page - 1) * 100);
        return all.slice(0, pageSize).map(toLiveModel);
      }
      all = await fetchStreams(6, (page - 1) * 200);
      var found = all.filter(function (r) { return matchesCategory(r, cateId); });
      return found.slice(0, pageSize).map(toLiveModel);
    },

    async getRoomDetail(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId) raiseError("INVALID_ARGS", "缺少房间号参数", { field: "roomId" });
      if (!validName(roomId)) raiseError("INVALID_ARGS", "房间号格式不对", { field: "roomId" });
      var all = await fetchStreams(4, 0);
      for (var i = 0; i < all.length; i += 1) {
        if (all[i].name.toLowerCase() === roomId.toLowerCase()) return toLiveModel(all[i]);
      }
      // Do not extract a master here: minting one for detail and
      // another for playback wastes single-use sessions and can
      // invalidate the playback one. Playback mints its own.
      return syntheticModel(roomId);
    },

    async getPlayback(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId) raiseError("INVALID_ARGS", "缺少房间号参数", { field: "roomId" });
      if (!validName(roomId)) raiseError("INVALID_ARGS", "房间号格式不对", { field: "roomId" });
      var url = await extractM3u8(roomId);
      var headers = { "Referer": OFFICIAL + "/" + roomId + "/", "Origin": OFFICIAL, "Sec-Fetch-Dest": "empty", "Sec-Fetch-Mode": "cors", "Sec-Fetch-Site": "cross-site", "Accept": "*/*", "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.6" };
      return [{ cdn: "默认线路", qualitys: await buildQualitys(roomId, url, headers) }];
    },

    async getLiveState(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId) raiseError("INVALID_ARGS", "缺少房间号参数", { field: "roomId" });
      try {
        var all = await fetchStreams(4, 0);
        for (var i = 0; i < all.length; i += 1) {
          if (all[i].name.toLowerCase() === roomId.toLowerCase()) return { liveState: "1" };
        }
        return { liveState: "0" };
      } catch (e) {
        return { liveState: "0" };
      }
    },

    async search(payload) {
      var p = asObject(payload);
      var keyword = asString(p.keyword).trim().toLowerCase();
      if (!keyword) return [];
      var page = positiveInt(p.page, 1, 100);
      var pageSize = positiveInt(p.pageSize, 20, 100);
      var all = await fetchStreams(6, 0);
      var matched = all.filter(function (r) {
        if (r.name.toLowerCase().indexOf(keyword) !== -1) return true;
        if (r.title.toLowerCase().indexOf(keyword) !== -1) return true;
        for (var i = 0; i < r.tags.length; i += 1) if (r.tags[i] === keyword) return true;
        return false;
      });
      var start = (page - 1) * pageSize;
      return matched.slice(start, start + pageSize).map(toLiveModel);
    },

    async resolveShare(payload) {
      var p = asObject(payload);
      var raw = firstNonEmpty([p.shareCode, p.shareText, p.text, p.url]);
      if (!raw) raiseError("INVALID_ARGS", "缺少分享链接或房间号", { field: "shareCode" });
      var urlMatch = raw.match(/https?:\/\/[^\s"'<>]+/i);
      if (!urlMatch) return null;
      var parsed = parseAllowedShareUrl(urlMatch[0]);
      if (!parsed) return null;
      var segs = parsed.path.replace(/^\/+|\/+$/g, "").split("/");
      var name = "";
      for (var i = 0; i < segs.length; i += 1) {
        if (segs[i] === "stream" && segs[i + 1]) { name = segs[i + 1]; break; }
      }
      if (!name) name = segs[0] || "";
      try { name = decodeURIComponent(name); } catch (e) {}
      if (!validName(name)) return null;
      return syntheticModel(name);
    },


    async getCredentialStatus() {
      try {
        var html = await requestText("credential_status", "https://chaturbate.com/", "text/html");
        var loggedIn = /auth\/logout|my_collection/i.test(html);
        return { loggedIn: loggedIn, valid: loggedIn,
          status: loggedIn ? "logged_in" : "anonymous",
          message: loggedIn ? "已登录" : "未登录，可在设置里登录" };
      } catch (e) {
        return { loggedIn: false, valid: false, status: "unknown", message: "登录状态查不到" };
      }
    },

    async validateCredential() {
      var s = await plugin.getCredentialStatus();
      return { valid: !!s.loggedIn, loggedIn: !!s.loggedIn, status: s.status, message: s.message };
    },

    async getDanmaku() {
      return { args: {}, headers: null };
    }
  };

  globalThis.LiveParsePlugin = plugin;
})();
