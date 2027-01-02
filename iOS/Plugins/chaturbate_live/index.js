(function () {
  "use strict";
  var PLUGIN_ID = "chaturbate_live";
  var LIVE_TYPE = "custom_chaturbate_live";
  var BASE = "https://chaturbateme.com";
  var OFFICIAL = "https://chaturbate.com";
  var UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
  // Base sections always first; every live hashtag from the official
  // tag table is appended after them (see fetchAllTags). Tag category
  // ids are "tag:<name>" so they never collide with section ids.
  var CATEGORIES = [
    ["all", "全部"], ["female", "女性"], ["male", "男性"], ["couple", "情侣"],
    ["trans", "跨性别"], ["new", "新人"]
  ];
  var GENDER_OF = { female: "f", male: "m", couple: "c", trans: "t" };
  var TAG_ZH = {
    asian: "亚洲", bigboobs: "巨乳", milf: "熟女", lovense: "Lovense",
    latina: "拉丁", ebony: "黑人", blonde: "金发", brunette: "棕发",
    redhead: "红发", teen: "少女", mature: "成熟", bbw: "丰满",
    petite: "娇小", skinny: "瘦", curvy: "曲线", pregnant: "怀孕",
    lesbian: "女同", squirt: "喷水", anal: "肛交", feet: "脚",
    tattoos: "纹身", hairy: "多毛", shaved: "剃毛", glasses: "眼镜",
    cosplay: "角色扮演", gaming: "游戏", music: "音乐", dance: "跳舞",
    smoking: "抽烟", shy: "害羞", cute: "可爱", bigass: "大屁股",
    smalltits: "小胸", bigtits: "大胸", natural: "天然", piercing: "穿孔",
    goth: "哥特", emo: "EMO", ahegao: "阿黑颜", deepthroat: "深喉",
    blowjob: "口交", dildo: "假阳具", vibrator: "震动棒", oil: "油",
    shower: "淋浴", outdoor: "户外", public: "公共", private: "私密",
    indian: "印度", japanese: "日本", korean: "韩国", chinese: "中国",
    thai: "泰国", filipina: "菲律宾", colombian: "哥伦比亚",
    russian: "俄罗斯", ukrainian: "乌克兰", british: "英国",
    american: "美国", german: "德国", french: "法国", italian: "意大利",
    spanish: "西班牙", brazilian: "巴西", mexican: "墨西哥",
    arab: "阿拉伯", turkish: "土耳其", persian: "波斯", israeli: "以色列",
    "18": "18岁", "19": "19岁", young: "年轻", new: "新人",
    fuckmachine: "炮机", controlher: "遥控", domi: "主导", submissive: "顺从",
    bdsm: "BDSM", spank: "打屁股", choke: "掐脖", gagging: "干呕",
    cumshow: "射精秀", pussy: "阴部", ass: "屁股", boobs: "胸",
    naked: "裸体", topless: "上空", striptease: "脱衣舞", twerk: "电臀",
    closeup: "特写", pov: "第一视角", roleplay: "角色扮演",
    girlfriend: "女友", wife: "人妻", mommy: "妈妈", daddy: "爸爸",
    couple: "情侣", threesome: "三人", group: "群交", gangbang: "轮奸",
    interracial: "跨种族", bbc: "黑人巨根", white: "白人",
    trans: "跨性别", shemale: "人妖", femboy: "伪娘", gay: "男同",
    bi: "双性", straight: "直男", muscle: "肌肉", hairychest: "胸毛",
    bigcock: "大鸡巴", smallcock: "小鸡巴", cum: "精液", facial: "颜射",
    swallow: "吞精", creampie: "内射", breeding: "繁殖", impregnate: "怀孕"
  };
  var tagCache = null; // { at: ms, tags: [{name, rooms, img}] }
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

  async function fetchStreams(pages, startOffset, extraQuery) {
    var out = [];
    var seen = {};
    for (var i = 0; i < pages; i += 1) {
      var offset = startOffset + i * 100;
      var text = await requestText("streams_list", BASE + "/api/streams?platform=chaturbate&offset=" + offset + "&limit=100" + (extraQuery || ""), "application/json");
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

  function tagTitle(t) {
    var zh = TAG_ZH[t.name];
    var label = zh ? "#" + t.name + " " + zh : "#" + t.name;
    return t.rooms ? label + " (" + t.rooms + ")" : label;
  }

  // All live hashtags from the official tag table
  // (/api/ts/hashtags/tag-table-data/, ~900 tags, limit=100/page).
  // Falls back to the aggregator tag list (top 500) if the official
  // endpoint is blocked, so categories never collapse to the old 10.
  async function fetchAllTags() {
    if (tagCache && Date.now() - tagCache.at < 600000) return tagCache.tags;
    var tags = [];
    try {
      var firstText = await requestText("tag_table",
        OFFICIAL + "/api/ts/hashtags/tag-table-data/?sort=-vc&limit=100&page=1",
        "application/json", { "Referer": OFFICIAL + "/tags/" });
      var first = JSON.parse(firstText);
      var total = Number(first && first.total) || 0;
      var collect = function (json) {
        var list = (json && json.hashtags) || [];
        for (var i = 0; i < list.length; i += 1) {
          var name = asString(list[i].hashtag).trim().toLowerCase();
          if (name) tags.push({ name: name, rooms: Number(list[i].room_count) || 0 });
        }
      };
      collect(first);
      var pages = Math.min(Math.ceil(total / 100), 20);
      for (var p = 2; p <= pages; p += 4) {
        var batch = [];
        for (var q = p; q < p + 4 && q <= pages; q += 1) {
          batch.push(requestText("tag_table",
            OFFICIAL + "/api/ts/hashtags/tag-table-data/?sort=-vc&limit=100&page=" + q,
            "application/json", { "Referer": OFFICIAL + "/tags/" })
            .then(function (t) { try { collect(JSON.parse(t)); } catch (e) {} })
            .catch(function () {}));
        }
        await Promise.all(batch);
      }
    } catch (e) { tags = []; }
    if (tags.length < 50) {
      try {
        var fbText = await requestText("tags_fallback", BASE + "/api/tags?limit=1000", "application/json");
        var fb = JSON.parse(fbText);
        var fbList = (fb && fb.data && fb.data.tags) || [];
        tags = [];
        for (var i = 0; i < fbList.length; i += 1) {
          var n = asString(fbList[i].name).trim().toLowerCase();
          if (n) tags.push({ name: n, rooms: Number(fbList[i].count) || 0 });
        }
      } catch (e) { /* keep whatever we have */ }
    }
    var seen = {}, out = [];
    tags.sort(function (a, b) { return b.rooms - a.rooms; });
    for (var j = 0; j < tags.length; j += 1) {
      if (seen[tags[j].name]) continue;
      seen[tags[j].name] = true;
      out.push(tags[j]);
    }
    if (out.length) tagCache = { at: Date.now(), tags: out };
    return out;
  }

  // Rooms for a section/tag straight from the official room list
  // (genders=/hashtags=/new_cams= server-side filters), so a tag
  // page is never empty just because nobody in the first few
  // hundred aggregated rooms carried it. Throws on failure; the
  // caller falls back to the aggregator's tag/category filter.
  async function fetchOfficialRooms(query, page, pageSize) {
    var offset = (page - 1) * pageSize;
    var text = await requestText("room_list",
      OFFICIAL + "/api/ts/roomlist/room-list/?limit=" + pageSize + "&offset=" + offset + query,
      "application/json", { "Referer": OFFICIAL + "/" });
    var json = JSON.parse(text);
    var rooms = (json && json.rooms) || [];
    var out = [];
    for (var i = 0; i < rooms.length; i += 1) {
      var r = rooms[i] || {};
      var name = asString(r.username).trim();
      if (!validName(name)) continue;
      out.push({
        name: name,
        title: asString(r.room_subject || r.subject).replace(/<[^>]*>/g, "").trim(),
        category: "", viewers: Number(r.num_users) || 0,
        thumb: asString(r.img), avatar: asString(r.img),
        m3u8: "", tags: [], language: ""
      });
    }
    return out;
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
      var tags = [];
      try { tags = await fetchAllTags(); } catch (e) { tags = []; }
      for (var j = 0; j < tags.length; j += 1) {
        sub.push({ id: "tag:" + tags[j].name, parentId: "all", title: tagTitle(tags[j]), icon: "", biz: "" });
      }
      return [{ id: "all", title: "CB直播", icon: "", biz: "", subList: sub }];
    },

    async getRooms(payload) {
      var p = asObject(payload);
      var cateId = asString(p.id).trim() || "all";
      var page = positiveInt(p.page, 1, 100);
      var pageSize = positiveInt(p.pageSize, 20, 100);
      if (cateId === "all") {
        var all = await fetchStreams(1, (page - 1) * pageSize);
        return all.slice(0, pageSize).map(toLiveModel);
      }
      var tag = cateId.indexOf("tag:") === 0 ? cateId.slice(4) : "";
      if (!tag && !GENDER_OF[cateId] && cateId !== "new") tag = cateId; // legacy tag ids
      var query = "";
      if (GENDER_OF[cateId]) query = "&genders=" + GENDER_OF[cateId];
      else if (cateId === "new") query = "&new_cams=true";
      else if (tag) query = "&hashtags=" + encodeURIComponent(tag);
      try {
        var rooms = await fetchOfficialRooms(query, page, pageSize);
        if (rooms.length) return rooms.map(toLiveModel);
      } catch (e) { /* fall through to aggregator filter */ }
      var extra = "";
      if (GENDER_OF[cateId]) extra = "&category=" + cateId;
      else if (cateId === "new") extra = "&tag=new";
      else if (tag) extra = "&tag=" + encodeURIComponent(tag);
      var list = await fetchStreams(1, (page - 1) * pageSize, extra);
      return list.slice(0, pageSize).map(toLiveModel);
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
