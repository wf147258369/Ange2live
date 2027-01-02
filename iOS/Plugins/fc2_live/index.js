(function () {
  "use strict";
  var PLUGIN_ID = "fc2_live";
  var LIVE_TYPE = "custom_fc2_live";
  var BASE = "https://live.fc2.com";
  var UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
  // FC2 live (Japan). Room list: official allchannellist.php JSON
  // (adult section first, general as fallback). Playback follows the
  // yt-dlp / fc2-live-dl route: memberApi.php -> getControlServer.php
  // -> control WebSocket get_hls_information -> HLS playlists.
  // Free rooms play anonymously; paid / login-only rooms need an FC2
  // account with points and are reported as such, never faked.
  var CATEGORIES = [
    ["all", "全部"], ["free", "免费"], ["paid", "付费"], ["adult", "成人"]
  ];
  var listCache = null; // { at, rooms }
  var wsSession = null;
  var wsHeartbeat = null;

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
  function raiseError(code, message, context) {
    var host = globalThis.Host;
    var ctx = context || {};
    if (host && typeof host.raise === "function") host.raise(code, message, ctx);
    throw new Error("LP_PLUGIN_ERROR:" + JSON.stringify({ code: code, message: message, context: ctx }));
  }
  function normalizeHttps(raw) {
    var s = asString(raw).trim();
    if (!s) return "";
    if (s.indexOf("//") === 0) return "https:" + s;
    if (/^http:\/\//i.test(s)) return "https://" + s.slice(7);
    return s;
  }
  function validId(id) { return /^[A-Za-z0-9_\-]{2,}$/.test(id); }
  function decodeEntities(s) {
    return asString(s)
      .replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">")
      .replace(/&quot;/g, "\"").replace(/&#39;/g, "'").replace(/&nbsp;/g, " ");
  }

  async function request(apiName, url, method, body, extraHeaders) {
    var host = globalThis.Host;
    if (!host || !host.http || typeof host.http.request !== "function") {
      raiseError("UNSUPPORTED", "宿主缺少网络请求能力", { api: apiName });
    }
    var headers = {
      "User-Agent": UA,
      "Accept": "application/json",
      "Accept-Language": "ja,en;q=0.8,zh-CN;q=0.6",
      "Referer": BASE + "/adult/",
      "Origin": BASE,
      "X-Requested-With": "XMLHttpRequest"
    };
    if (body) headers["Content-Type"] = "application/x-www-form-urlencoded";
    if (extraHeaders) {
      var ks = Object.keys(extraHeaders);
      for (var i = 0; i < ks.length; i += 1) headers[ks[i]] = extraHeaders[ks[i]];
    }
    var resp;
    try {
      resp = await host.http.request({
        platformId: PLUGIN_ID,
        authMode: "platform_cookie",
        request: { url: url, method: method || "GET", headers: headers, body: body || undefined, timeout: 10 }
      });
    } catch (err) {
      var msg = asString(err && err.message ? err.message : err);
      var isTimeout = /timeout|timed out/i.test(msg);
      raiseError(isTimeout ? "TIMEOUT" : "NETWORK", isTimeout ? "上游请求超时，请稍后重试" : "网络请求失败，请检查网络后重试", { api: apiName });
    }
    var status = Number(resp && (resp.status || resp.statusCode || 0));
    if (status === 403) raiseError("BLOCKED", "平台暂时限制访问，请稍后重试", { api: apiName, httpStatus: "403" });
    if (status === 429 || status === 503) raiseError("RATE_LIMITED", "请求过于频繁，请稍后再试", { api: apiName, httpStatus: String(status) });
    if (status < 200 || status >= 300) {
      raiseError("UPSTREAM", "平台接口返回异常状态", { api: apiName, httpStatus: status ? String(status) : "0" });
    }
    return asString(resp && (resp.bodyText || resp.body || ""));
  }

  function parseChannel(c) {
    c = asObject(c);
    var id = firstNonEmpty([c.id, c.channelid, c.channel_id, c.streamid, c.fc2id]);
    if (!validId(id)) return null;
    var fee = Number(c.fee != null ? c.fee : (c.amount != null ? c.amount : 0)) || 0;
    var img = firstNonEmpty([c.image, c.img, c.thumb, c.thumbnail, c.icon]);
    if (!img && c.images && c.images.length) img = asString(c.images[0]);
    return {
      id: id,
      name: decodeEntities(firstNonEmpty([c.name, c.tname, c.username, c.title, id])),
      title: decodeEntities(firstNonEmpty([c.title, c.info, c.description, c.name, id])),
      thumb: normalizeHttps(img),
      viewers: Number(c.count != null ? c.count : (c.viewers != null ? c.viewers : 0)) || 0,
      adult: Number(c.adult || 0) === 1 || c.adult === true,
      fee: fee,
      category: asString(c.category_name || c.category || "")
    };
  }

  async function fetchChannelList() {
    if (listCache && Date.now() - listCache.at < 60000) return listCache.rooms;
    var urls = [BASE + "/adult/contents/allchannellist.php", BASE + "/contents/allchannellist.php"];
    var lastErr = null;
    for (var u = 0; u < urls.length; u += 1) {
      try {
        var text = await request("channel_list", urls[u], "GET");
        var json = JSON.parse(text);
        var channels = json && (json.channel || json.channels || json.data);
        if (!channels || typeof channels.length !== "number" || !channels.length) continue;
        var rooms = [], seen = {};
        for (var i = 0; i < channels.length; i += 1) {
          var r = parseChannel(channels[i]);
          if (!r || seen[r.id]) continue;
          seen[r.id] = true;
          if (u === 0) r.adult = true;
          rooms.push(r);
        }
        if (rooms.length) {
          rooms.sort(function (a, b) { return b.viewers - a.viewers; });
          listCache = { at: Date.now(), rooms: rooms };
          return rooms;
        }
      } catch (e) { lastErr = e; }
    }
    if (lastErr) throw lastErr;
    raiseError("INVALID_RESPONSE", "FC2 房间列表为空，请稍后重试", { api: "channel_list" });
  }

  function toLiveModel(r) {
    return {
      userName: r.name || r.id,
      roomTitle: (r.fee > 0 ? "[付费] " : "") + (r.title || r.name || r.id),
      roomCover: r.thumb || "",
      userHeadImg: r.thumb || "",
      liveType: LIVE_TYPE,
      liveState: "1",
      userId: r.id,
      roomId: r.id,
      liveWatchedCount: String(r.viewers || 0),
      biz: ""
    };
  }
  function syntheticModel(id) {
    var m = toLiveModel({ id: id, name: id, title: id, thumb: "", viewers: 0, fee: 0 });
    m.liveState = "0";
    return m;
  }

  async function fetchMeta(roomId) {
    var body = "channel=1&profile=1&user=1&streamid=" + encodeURIComponent(roomId);
    var text = await request("member_api", BASE + "/api/memberApi.php", "POST", body);
    var json;
    try { json = JSON.parse(text); } catch (e) {
      raiseError("PARSE", "平台返回数据无法解析", { api: "member_api" });
    }
    var data = asObject(json && json.data);
    var channel = asObject(data.channel_data);
    if (!channel.channelid && !channel.version) {
      raiseError("NOT_LIVE", "她没开播", { api: "playback", roomId: roomId });
    }
    return { channel: channel, profile: asObject(data.profile_data) };
  }

  function stopWs() {
    if (wsHeartbeat && typeof clearInterval === "function") clearInterval(wsHeartbeat);
    wsHeartbeat = null;
    if (wsSession) {
      var s = wsSession;
      wsSession = null;
      try { s.close({ code: 1000 }); } catch (e) {}
    }
  }

  // Control WebSocket: wait connect_complete, ask get_hls_information,
  // collect playlists from the _response_ frame. Session stays open
  // with heartbeat while playing (FC2 drops streams without it).
  function fetchPlaylists(wsUrl, orzRaw) {
    return new Promise(function (resolve, reject) {
      var host = globalThis.Host;
      if (!host || !host.ws || typeof host.ws.open !== "function") {
        reject(new Error("宿主缺少 WebSocket 能力"));
        return;
      }
      var done = false;
      var timer = null;
      function finish(err, value) {
        if (done) return;
        done = true;
        if (timer && typeof clearTimeout === "function") clearTimeout(timer);
        if (err) reject(err); else resolve(value);
      }
      if (typeof setTimeout === "function") {
        timer = setTimeout(function () { finish(new Error("取流超时")); }, 15000);
      }
      var headers = { "Origin": BASE, "Referer": BASE + "/adult/", "User-Agent": UA };
      if (orzRaw) headers["Cookie"] = "l_ortkn=" + orzRaw;
      host.ws.open({ url: wsUrl, headers: headers, timeoutMs: 12000 }).then(function (session) {
        stopWs();
        wsSession = session;
        var sent = false;
        session.onMessage(function (event) {
          if (!event) return;
          if (event.type === "error") { finish(new Error(asString(event.message) || "WebSocket 错误")); return; }
          if (event.type === "closed") { if (!done) finish(new Error("连接被关闭")); return; }
          if (event.type !== "text") return;
          var data;
          try { data = JSON.parse(asString(event.text)); } catch (e) { return; }
          if (!data) return;
          if (data.name === "connect_complete" && !sent) {
            sent = true;
            session.send({ type: "text", text: "{\"name\":\"get_hls_information\",\"arguments\":{},\"id\":1}" }).catch(function (err) {
              finish(err instanceof Error ? err : new Error(asString(err)));
            });
            return;
          }
          if (data.name === "_response_" && Number(data.id) === 1) {
            var args = asObject(data.arguments);
            var lists = [];
            var keys = ["playlists", "playlists_middle_latency", "playlists_high_latency"];
            for (var k = 0; k < keys.length; k += 1) {
              var arr = args[keys[k]];
              if (arr && typeof arr.length === "number") {
                for (var i = 0; i < arr.length; i += 1) {
                  var p = asObject(arr[i]);
                  if (asString(p.url)) lists.push({ mode: Number(p.mode || 0), url: asString(p.url) });
                }
              }
            }
            if (lists.length) {
              // Keep heartbeat alive during playback.
              if (typeof setInterval === "function") {
                var hbId = 1;
                wsHeartbeat = setInterval(function () {
                  hbId += 1;
                  try {
                    session.send({ type: "text", text: "{\"name\":\"heartbeat\",\"arguments\":{},\"id\":" + hbId + "}" });
                  } catch (e) {}
                }, 30000);
              }
              finish(null, lists);
            } else {
              finish(new Error("没有可播放的流"));
            }
            return;
          }
          if (data.name === "control_disconnection" || data.name === "error") {
            var code = Number(asObject(data.arguments).code || 0);
            finish(new Error("control_disconnection:" + code));
          }
        });
      }).catch(function (err) {
        finish(err instanceof Error ? err : new Error(asString(err && err.message ? err.message : err)));
      });
    });
  }

  var MODE_LABEL = { 50: "3Mbps", 40: "2Mbps", 30: "1.2Mbps", 20: "400Kbps", 10: "150Kbps", 90: "仅声音" };

  var plugin = {
    apiVersion: 1,

    async getCategories() {
      var sub = [];
      for (var i = 0; i < CATEGORIES.length; i += 1) {
        sub.push({ id: CATEGORIES[i][0], parentId: "all", title: CATEGORIES[i][1], icon: "", biz: "" });
      }
      return [{ id: "all", title: "FC2直播", icon: "", biz: "", subList: sub }];
    },

    async getRooms(payload) {
      var p = asObject(payload);
      var cateId = asString(p.id).trim() || "all";
      var page = positiveInt(p.page, 1, 100);
      var pageSize = positiveInt(p.pageSize, 20, 100);
      var rooms = await fetchChannelList();
      var filtered = rooms.filter(function (r) {
        if (cateId === "free") return !(r.fee > 0);
        if (cateId === "paid") return r.fee > 0;
        if (cateId === "adult") return r.adult;
        return true;
      });
      var start = (page - 1) * pageSize;
      return filtered.slice(start, start + pageSize).map(toLiveModel);
    },

    async getRoomDetail(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId || !validId(roomId)) raiseError("INVALID_ARGS", "房间号格式不对", { field: "roomId" });
      try {
        var rooms = await fetchChannelList();
        for (var i = 0; i < rooms.length; i += 1) {
          if (rooms[i].id === roomId) return toLiveModel(rooms[i]);
        }
      } catch (e) {}
      return syntheticModel(roomId);
    },

    async getPlayback(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId || !validId(roomId)) raiseError("INVALID_ARGS", "房间号格式不对", { field: "roomId" });
      var meta = await fetchMeta(roomId);
      var channel = meta.channel;
      var body = "channel_id=" + encodeURIComponent(asString(channel.channelid) || roomId) +
        "&mode=play&orz=&channel_version=" + encodeURIComponent(asString(channel.version)) +
        "&client_version=" + encodeURIComponent("2.2.1 [1]") +
        "&client_type=pc&client_app=browser_hls&ipv6=";
      var text = await request("control_server", BASE + "/api/getControlServer.php", "POST", body);
      var ctrl;
      try { ctrl = JSON.parse(text); } catch (e) {
        raiseError("PARSE", "平台返回数据无法解析", { api: "control_server" });
      }
      var wsBase = asString(ctrl && ctrl.url).trim();
      var token = asString(ctrl && ctrl.control_token).trim();
      if (!wsBase || !token) {
        if (Number(channel.fee || 0) > 0 || Number(channel.amount || 0) > 0) {
          raiseError("NOT_LIVE", "付费房，要 FC2 账号点数才能看", { api: "playback", roomId: roomId, reason: "paid" });
        }
        if (Number(channel.login_only || 0) === 1) {
          raiseError("NOT_LIVE", "登录限定房，先在插件设置里登录 FC2", { api: "playback", roomId: roomId, reason: "login_only" });
        }
        raiseError("NOT_LIVE", "她没开播", { api: "playback", roomId: roomId });
      }
      var wsUrl = wsBase + (wsBase.indexOf("?") === -1 ? "?" : "&") + "control_token=" + encodeURIComponent(token);
      var playlists;
      try {
        playlists = await fetchPlaylists(wsUrl, asString(ctrl.orz_raw));
      } catch (err) {
        var msg = asString(err && err.message ? err.message : err);
        if (Number(channel.fee || 0) > 0 || Number(channel.amount || 0) > 0) {
          raiseError("NOT_LIVE", "付费房，要 FC2 账号点数才能看", { api: "playback", roomId: roomId, reason: "paid" });
        }
        raiseError("UPSTREAM", "FC2 取流失败：" + msg, { api: "playback", roomId: roomId });
      }
      var seen = {}, qualitys = [];
      // mode可能是字符串:"90"===90不成立会把仅声音排第一,
      // 播出来有声音没画面。统一转数字,有画面档就丢掉仅声音。
      playlists.forEach(function (pl) { pl.mode = Number(pl.mode) || 0; });
      if (playlists.some(function (pl) { return pl.mode !== 90; })) {
        playlists = playlists.filter(function (pl) { return pl.mode !== 90; });
      }
      playlists.sort(function (a, b) { return b.mode - a.mode; });
      for (var i = 0; i < playlists.length; i += 1) {
        var pl = playlists[i];
        if (seen[pl.url]) continue;
        seen[pl.url] = true;
        qualitys.push({
          roomId: roomId,
          title: MODE_LABEL[pl.mode] || ("档位" + pl.mode),
          qn: pl.mode === 90 ? 1 : pl.mode * 100,
          url: normalizeHttps(pl.url),
          liveCodeType: "m3u8",
          liveType: LIVE_TYPE,
          userAgent: UA,
          headers: { "Referer": BASE + "/" + roomId + "/", "Origin": BASE }
        });
      }
      if (!qualitys.length) raiseError("NOT_LIVE", "她没开播", { api: "playback", roomId: roomId });
      return [{ cdn: "默认线路", qualitys: qualitys }];
    },

    async getLiveState(payload) {
      var p = asObject(payload);
      var roomId = firstNonEmpty([p.roomId, p.userId, p.id]);
      if (!roomId) return { liveState: "0" };
      try {
        var rooms = await fetchChannelList();
        for (var i = 0; i < rooms.length; i += 1) {
          if (rooms[i].id === roomId) return { liveState: "1" };
        }
      } catch (e) {}
      return { liveState: "0" };
    },

    async search(payload) {
      var p = asObject(payload);
      var keyword = asString(p.keyword).trim().toLowerCase();
      if (!keyword) return [];
      var page = positiveInt(p.page, 1, 100);
      var pageSize = positiveInt(p.pageSize, 20, 100);
      var rooms = await fetchChannelList();
      var matched = rooms.filter(function (r) {
        return r.id.toLowerCase().indexOf(keyword) !== -1 ||
          r.name.toLowerCase().indexOf(keyword) !== -1 ||
          r.title.toLowerCase().indexOf(keyword) !== -1;
      });
      var start = (page - 1) * pageSize;
      return matched.slice(start, start + pageSize).map(toLiveModel);
    },

    async resolveShare(payload) {
      var p = asObject(payload);
      var raw = firstNonEmpty([p.shareCode, p.shareText, p.text, p.url]);
      if (!raw) raiseError("INVALID_ARGS", "缺少分享链接或房间号", { field: "shareCode" });
      var m = raw.match(/live\.fc2\.com\/(?:adult\/)?([A-Za-z0-9_\-]+)/i);
      if (!m || !validId(m[1])) return null;
      return syntheticModel(m[1]);
    }
  };

  globalThis.LiveParsePlugin = plugin;
})();
