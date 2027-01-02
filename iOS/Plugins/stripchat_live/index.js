(function () {
  "use strict";
  var PLUGIN_ID = "stripchat_live";
  var LIVE_TYPE = "custom_stripchat_live";
  var BASE = "https://chaturbateme.com";
  var UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
  // Base sections always first; every tag in use across live rooms
  // is aggregated and appended after them (see fetchAllTags). Tag
  // category ids are "tag:<name>".
  var CATEGORIES = [
    ["all", "全部"], ["zh", "中文"], ["female", "女性"], ["male", "男性"],
    ["couple", "情侣"], ["trans", "跨性别"]
  ];
  var TAG_ZH = {
    "asian": "亚洲", "chinese": "中国", "japanese": "日本", "korean": "韩国",
    "thai": "泰国", "vietnamese": "越南", "filipina": "菲律宾", "indian": "印度",
    "latina": "拉丁", "latin": "拉丁", "ebony": "黑人", "white": "白人",
    "arab": "阿拉伯", "middle-eastern": "中东", "russian": "俄罗斯",
    "ukrainian": "乌克兰", "colombian": "哥伦比亚", "brazilian": "巴西",
    "mexican": "墨西哥", "german": "德国", "french": "法国", "italian": "意大利",
    "spanish": "西班牙", "british": "英国", "american": "美国", "canadian": "加拿大",
    "romanian": "罗马尼亚", "venezuelan": "委内瑞拉", "kenyan": "肯尼亚",
    "african": "非洲", "turkish": "土耳其", "persian": "波斯",
    "young": "年轻", "teen": "少女", "milf": "熟女", "mature": "成熟",
    "granny": "奶奶", "student": "学生", "new": "新人", "deluxe": "豪华",
    "blonde": "金发", "brunettes": "棕发", "redhead": "红发", "black-hair": "黑发",
    "hairy": "多毛", "shaven": "剃毛", "tattoos": "纹身", "glasses": "眼镜",
    "petite": "娇小", "skinny": "瘦", "curvy": "曲线", "bbw": "丰满",
    "chubbies": "微胖", "big-ass": "大屁股", "bubblebutt": "蜜桃臀",
    "big-tits": "大胸", "small-tits": "小胸", "big-nipples": "大乳头",
    "big-clit": "大阴蒂", "pregnant": "怀孕", "muscle": "肌肉",
    "squirt": "喷水", "anal": "肛交", "blowjob": "口交", "deepthroat": "深喉",
    "masturbation": "自慰", "fingering": "手指", "doggy-style": "狗式",
    "cowgirl": "女上位", "69-position": "69式", "facesitting": "坐脸",
    "foot-fetish": "恋足", "titty-fuck": "乳交", "handjob": "手活",
    "fisting": "拳交", "double-penetration": "双插", "ass-to-mouth": "肛到口",
    "spanking": "打屁股", "gagging": "干呕", "dirty-talk": "脏话",
    "joi": "指令手活", "jerk-off-instruction": "指令手活", "orgasm": "高潮",
    "ejaculation": "射精", "facial": "颜射", "swallow": "吞精",
    "creampie": "内射", "cum": "精液", "pov": "第一视角",
    "lovense": "Lovense", "interactive-toys": "互动玩具", "sex-toys": "玩具",
    "dildo-or-vibrator": "假阳具/震动棒", "fuck-machine": "炮机",
    "anal-toys": "肛门玩具", "nipple-toys": "乳头玩具", "strapon": "穿戴式",
    "topless": "露胸", "nude": "裸体", "striptease": "脱衣舞",
    "erotic-dance": "艳舞", "twerk": "电臀", "oil-show": "油秀",
    "shower": "淋浴", "outdoor": "户外", "smoking": "抽烟",
    "cosplay": "角色扮演", "roleplay": "角色扮演", "goth": "哥特",
    "emo": "EMO", "tomboy": "假小子", "heels": "高跟鞋", "corset": "束腰",
    "upskirt": "裙底", "camel-toe": "骆驼趾", "hd": "高清", "vr": "VR",
    "mobile": "手机播", "cam2cam": "双向视频", "sexting": "私聊",
    "ticket-and-group-shows": "购票秀", "recordable-privates": "可录私密",
    "recordable-publics": "可录公开", "luxurious-privates": "豪华私密",
    "middle-priced-privates": "中价私密", "lesbian": "女同", "gay": "男同",
    "bisexual": "双性", "trans": "跨性别", "femboy": "伪娘",
    "bdsm": "BDSM", "humiliation": "羞辱", "kissing": "接吻",
    "swingers": "换妻", "group": "群交", "threesome": "三人",
    "big-cock": "大鸡巴", "small-cock": "小鸡巴", "cock-rating": "评鸡巴",
    "hairy-armpits": "腋毛", "mustache": "胡子", "beardy": "络腮胡",
    "shy": "害羞", "cute": "可爱", "glamour": "魅力", "pump": "泵",
    "power-bottom": "强受", "studs": "种马", "daddy": "爸爸", "mommy": "妈妈"
  };
  var tagCache = null; // { at: ms, tags: [{name, rooms}] }
  var ALLOWED = { "stripchat.com": true, "www.stripchat.com": true, "chaturbateme.com": true, "www.chaturbateme.com": true };
  var RESERVED = { "zh": true, "stream": true, "api": true, "login": true, "signup": true, "tags": true, "female-cams": true, "male-cams": true, "couple-cams": true, "trans-cams": true };

  function asObject(v) { return v && typeof v === "object" ? v : {}; }
  var danmakuSessions = {};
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
    return /^[A-Za-z0-9_\-\.]{2,}$/.test(name) && !RESERVED[name.toLowerCase()] && name.toLowerCase().indexOf("stripchat_") !== 0;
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
        authMode: (url.indexOf("://stripchat.com/") >= 0 || url.indexOf("://www.stripchat.com/") >= 0) ? "platform_cookie" : "none",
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
      var text = await requestText("streams_list", BASE + "/api/streams?platform=stripchat&offset=" + offset + "&limit=100" + (extraQuery || ""), "application/json");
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
        if (!item || item.platform !== "stripchat") continue;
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
    if (cateId === "zh") return r.language.indexOf("zh") === 0;
    if (r.category === cateId) return true;
    for (var i = 0; i < r.tags.length; i += 1) if (r.tags[i] === cateId) return true;
    return false;
  }

  function tagTitle(t) {
    var zh = TAG_ZH[t.name];
    var label = zh ? "#" + t.name + " " + zh : "#" + t.name;
    return t.rooms ? label + " (" + t.rooms + ")" : label;
  }

  // Every tag in use: ST rooms each carry their full category tag
  // set, so aggregating 2000 live rooms (20 pages, batches of 5)
  // surfaces the whole live tag vocabulary with room counts.
  // Cached 10 minutes so reopening categories is instant.
  async function fetchAllTags() {
    if (tagCache && Date.now() - tagCache.at < 600000) return tagCache.tags;
    var counts = {};
    for (var p = 0; p < 20; p += 5) {
      var batch = [];
      for (var q = p; q < p + 5; q += 1) {
        batch.push(fetchStreams(1, q * 100).then(function (rooms) {
          for (var i = 0; i < rooms.length; i += 1) {
            var seen = {};
            for (var j = 0; j < rooms[i].tags.length; j += 1) {
              var t = rooms[i].tags[j];
              if (!t || seen[t]) continue;
              seen[t] = true;
              counts[t] = (counts[t] || 0) + 1;
            }
          }
        }).catch(function () {}));
      }
      await Promise.all(batch);
    }
    var skip = { girls: true, couples: true, men: true, trans: true };
    var out = [];
    var names = Object.keys(counts);
    for (var i = 0; i < names.length; i += 1) {
      if (skip[names[i]]) continue;
      out.push({ name: names[i], rooms: counts[names[i]] });
    }
    out.sort(function (a, b) { return b.rooms - a.rooms; });
    if (out.length) tagCache = { at: Date.now(), tags: out };
    return out;
  }

  async function extractM3u8(roomId) {
    var html = await requestText("room_page", BASE + "/zh/stream/" + encodeURIComponent(roomId), "text/html,application/xhtml+xml");
    var clean = html.split("\\/").join("/").split("\\u0026").join("&").split("&amp;").join("&");
    // Restream master has no .m3u8 suffix (…/stripchat/<name>?sn=<id>),
    // so the .m3u8 regex below misses it and playback died for rooms
    // outside the first list pages (tag pages). Build it from sn.
    var snMatch = clean.match(new RegExp("restream\\.chaturbateme\\.com/stripchat/" + roomId.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "\\?sn=(\\d+)", "i"))
      || clean.match(/[?&]sn=(\d{5,})/)
      || clean.match(/thumbs\/\d+\/(\d{5,})/);
    if (snMatch) return "https://restream.chaturbateme.com/stripchat/" + roomId + "?sn=" + snMatch[1];
    var re = /https:\/\/[^\s"'<>]+\.m3u8[^\s"'<>]*/g;
    var urls = [];
    var m;
    while ((m = re.exec(clean)) !== null) urls.push(m[0]);
    if (!urls.length) {
      var lower = clean.toLowerCase();
      if (lower.indexOf("private show") !== -1 || clean.indexOf("私密秀") !== -1) {
        raiseError("NOT_LIVE", "她在私密秀里，暂时看不了", { api: "playback", roomId: roomId, reason: "private_show" });
      }
      raiseError("NOT_LIVE", "她没开播", { api: "playback", roomId: roomId });
    }
    urls.sort(function (a, b) {
      function score(u) {
        var v = 0;
        if (u.indexOf("restream") !== -1) v += 12;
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
  function unwrapRestream(url) {
    var m = asString(url).match(/[?&]url=([^&]+)/);
    if (!m) return "";
    try { return decodeURIComponent(m[1]); } catch (e) { return ""; }
  }
  async function probeVariant(url, headers) {
    try {
      var text = await requestText("variant_playlist", url, "application/vnd.apple.mpegurl,*/*", headers);
      return text.indexOf("#EXTM3U") !== -1 && text.indexOf("MOUFLON-ADVERT") === -1;
    } catch (e) { return false; }
  }
  async function buildQualitys(roomId, masterUrl, headers) {
    var qualitys = [{
      roomId: roomId, title: "原画", qn: 10000, url: masterUrl,
      liveCodeType: "m3u8", liveType: LIVE_TYPE, userAgent: UA, headers: headers
    }];
    var variants = [];
    try {
      var text = await requestText("master_playlist", masterUrl, "application/vnd.apple.mpegurl,*/*", headers);
      if (text.indexOf("#EXT-X-STREAM-INF") === -1) return qualitys;
      variants = parseVariants(masterUrl, text);
    } catch (e) { return qualitys; }
    if (!variants.length) return qualitys;
    // 按房间差异实测(2027-01-02):一半房间变体 200 能播,一半房间
    // 所有档位直连/代理都 403(模型地区/付费限制),auto master 变体
    // 是 mouflon 广告假流。直连地址(解包 restream 的 url 参数,带
    // pkey)用手机自己 IP 拉,代理作备用;探活都 403 就明确报错,
    // 不让播放器一直正在连接。
    var direct = [], proxy = [];
    for (var i = 0; i < variants.length; i += 1) {
      var v = variants[i];
      var label = v.height ? v.height + "p" : Math.round(v.bandwidth / 1000) + "kbps";
      var qn = v.height || Math.round(v.bandwidth / 1000);
      var inner = unwrapRestream(v.url);
      if (inner && inner !== v.url) {
        direct.push({ roomId: roomId, title: label, qn: qn, url: inner,
          liveCodeType: "m3u8", liveType: LIVE_TYPE, userAgent: UA, headers: headers });
        proxy.push({ roomId: roomId, title: "备用 " + label, qn: qn, url: v.url,
          liveCodeType: "m3u8", liveType: LIVE_TYPE, userAgent: UA, headers: headers });
      } else {
        direct.push({ roomId: roomId, title: label, qn: qn, url: v.url,
          liveCodeType: "m3u8", liveType: LIVE_TYPE, userAgent: UA, headers: headers });
      }
    }
    direct.sort(function (a, b) { return b.qn - a.qn; });
    proxy.sort(function (a, b) { return b.qn - a.qn; });
    if (direct.length) direct[0].title = "原画 " + direct[0].title;
    var directOk = direct.length ? await probeVariant(direct[0].url, headers) : false;
    if (directOk) return direct.concat(proxy);
    var proxyOk = proxy.length ? await probeVariant(proxy[0].url, headers) : false;
    if (proxyOk) {
      proxy[0].title = "原画 " + proxy[0].title.replace("备用 ", "");
      return proxy.concat(direct);
    }
    raiseError("BLOCKED", "这个房间的流被限制了（403），换个房间试试", { api: "playback", roomId: roomId, httpStatus: "403" });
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
      return [{ id: "all", title: "ST直播", icon: "", biz: "", subList: sub }];
    },

    async getRooms(payload) {
      var p = asObject(payload);
      var cateId = asString(p.id).trim() || "all";
      var page = positiveInt(p.page, 1, 100);
      var pageSize = positiveInt(p.pageSize, 20, 100);
      // Server-side tag/category filter: a tag page pulls its own
      // rooms directly instead of filtering the first few hundred.
      var extra = "";
      if (cateId === "zh") extra = "&tag=chinese";
      else if (cateId === "female" || cateId === "male" || cateId === "couple" || cateId === "trans") extra = "&category=" + cateId;
      else if (cateId.indexOf("tag:") === 0) extra = "&tag=" + encodeURIComponent(cateId.slice(4));
      else if (cateId !== "all") extra = "&tag=" + encodeURIComponent(cateId); // legacy tag ids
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
      // Not in live list = offline; do not extract stale m3u8.
      return syntheticModel(roomId);
    },

    async getPlayback(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId) raiseError("INVALID_ARGS", "缺少房间号参数", { field: "roomId" });
      if (!validName(roomId)) raiseError("INVALID_ARGS", "房间号格式不对", { field: "roomId" });
      // Direct room-page extract first: scanning 6 list pages
      // sequentially kept low-ranked rooms on 正在连接 forever
      // (xiaxia868: danmaku rolling, picture never connected).
      var url = "";
      try { url = await extractM3u8(roomId); } catch (e) { url = ""; }
      if (!url) {
        // Tag-category rooms can rank far below the first pages;
        // scan 2000 rooms in parallel batches before giving up.
        for (var p0 = 0; p0 < 20 && !url; p0 += 5) {
          var batch = [];
          for (var q = p0; q < p0 + 5; q += 1) {
            batch.push(fetchStreams(1, q * 100).catch(function () { return []; }));
          }
          var pages = await Promise.all(batch);
          for (var pi = 0; pi < pages.length && !url; pi += 1) {
            for (var i = 0; i < pages[pi].length; i += 1) {
              if (pages[pi][i].name.toLowerCase() === roomId.toLowerCase() && pages[pi][i].m3u8) {
                url = pages[pi][i].m3u8; break;
              }
            }
          }
        }
      }
      if (!url) raiseError("NOT_LIVE", "她没开播", { api: "playback", roomId: roomId });
      var headers = { "Referer": "https://zh.stripchat.com/" + roomId };
      return [{ cdn: "默认线路", qualitys: await buildQualitys(roomId, url, headers) }];
    },

    async getLiveState(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId) raiseError("INVALID_ARGS", "缺少房间号参数", { field: "roomId" });
      try {
        var all = await fetchStreams(6, 0);
        for (var i = 0; i < all.length; i += 1) {
          if (all[i].name.toLowerCase() === roomId.toLowerCase()) return { liveState: "1" };
        }
        // Not in the live list = offline. The room-page fallback
        // returned stale m3u8 URLs for ended streams, so favorites
        // kept showing 正在直播 after the streamer went offline.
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
        var html = await requestText("credential_status", "https://stripchat.com/", "text/html");
        var loggedIn = /logout|myAccount|userId|isLoggedIn/i.test(html);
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

    async getDanmaku(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId || !validName(roomId)) return { args: {}, headers: null };
      var sn = "";
      try {
        var all = await fetchStreams(6, 0);
        for (var i = 0; i < all.length; i += 1) {
          if (all[i].name.toLowerCase() === roomId.toLowerCase()) {
            var m = /[?&]sn=(\d+)/.exec(all[i].m3u8 || "") || /thumbs\/\d+\/(\d+)/.exec(all[i].thumb || "");
            if (m) sn = m[1];
            break;
          }
        }
      } catch (e) {}
      if (!sn) return { args: {}, headers: null };
      return {
        args: { modelId: sn, roomId: roomId },
        headers: {
          "User-Agent": UA,
          "Accept": "application/json",
          "X-Requested-With": "XMLHttpRequest",
          "Referer": "https://stripchat.com/" + roomId
        },
        transport: {
          kind: "http_polling",
          url: "https://stripchat.com/api/front/v2/models/" + sn + "/chat",
          polling: { method: "GET", intervalMs: 4000, sendOnConnect: true }
        },
        runtime: { driver: "plugin_js_v1", protocolId: "stripchat_chat_poll", protocolVersion: "1" }
      };
    },

    async createDanmakuSession(payload) {
      var p = asObject(payload);
      var cid = asString(p.connectionId);
      danmakuSessions[cid] = { lastId: 0, primed: false };
      return { ok: true, timer: { mode: "polling", intervalMs: 4000 },
        poll: { method: "GET" } };
    },

    async onDanmakuOpen() {
      return { ok: true, timer: { mode: "polling", intervalMs: 4000 } };
    },

    async onDanmakuTick() {
      return { ok: true, timer: { mode: "polling", intervalMs: 4000 },
        poll: { method: "GET" } };
    },

    async onDanmakuFrame(payload) {
      var p = asObject(payload);
      var cid = asString(p.connectionId);
      var sess = danmakuSessions[cid] || (danmakuSessions[cid] = { lastId: 0, primed: false });
      var messages = [];
      try {
        var json = JSON.parse(asString(p.text));
        var list = (json && json.messages) || [];
        var fresh = [];
        for (var i = 0; i < list.length; i += 1) {
          var item = list[i] || {};
          var id = Number(item.id || 0);
          if (id > sess.lastId) fresh.push(item);
          if (id > sess.lastId) sess.lastId = id;
        }
        if (!sess.primed) { fresh = fresh.slice(-15); sess.primed = true; }
        for (var j = 0; j < fresh.length; j += 1) {
          var it = fresh[j];
          var details = asObject(it.details);
          var user = asObject(it.userData);
          var nick = asString(user.username).trim() || "观众";
          var body = asString(details.body).trim();
          var text = "";
          if (it.type === "text" && body) text = body;
          else if (it.type === "tip") text = "打赏了 " + asString(details.amount) + " 代币" + (body ? "：" + body : "");
          else if (it.type === "lovense") continue;
          else if (body) text = body;
          else continue;
          messages.push({ text: text, nickname: nick });
        }
      } catch (e) {}
      return { ok: true, messages: messages,
        timer: { mode: "polling", intervalMs: 4000 } };
    },

    async destroyDanmakuSession(payload) {
      var p = asObject(payload);
      delete danmakuSessions[asString(p.connectionId)];
      return { ok: true, timer: { mode: "off" } };
    }
  };

  globalThis.LiveParsePlugin = plugin;
})();
