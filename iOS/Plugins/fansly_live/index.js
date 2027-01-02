(function(){
  "use strict";
  var PLUGIN_ID="fansly_live", LIVE_TYPE="custom_fansly_live", BASE="https://fansly.com", PLATFORM_NAME="Fansly";
  var UA="Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1";
  function asObject(v){return v&&typeof v==="object"?v:{}}
  function asString(v){if(typeof v==="string")return v;if(typeof v==="number"&&isFinite(v))return String(v);return""}
  function firstNonEmpty(l){for(var i=0;i<l.length;i++){var s=asString(l[i]).trim();if(s)return s}return""}
  function positiveInt(v,f,m){var n=f;if(typeof v==="number"&&v>0&&Math.floor(v)===v)n=v;else if(typeof v==="string"&&/^\d+$/.test(v.trim()))n=Number(v.trim());if(!n||n<1)n=f;return m&&n>m?m:n}
  function raiseError(c,m,ctx){var h=globalThis.Host;ctx=ctx||{};if(h&&typeof h.raise==="function")h.raise(c,m,ctx);throw new Error("LP_PLUGIN_ERROR:"+JSON.stringify({code:c,message:m,context:ctx}))}
  async function request(api,url,method,body,extra,authMode){
    var host=globalThis.Host;
    if(!host||!host.http||typeof host.http.request!=="function")raiseError("UNSUPPORTED","宿主缺少网络请求能力",{api:api});
    var headers={"User-Agent":UA,"Accept":"application/json,text/html,*/*","Referer":BASE+"/","Origin":BASE};
    if(extra){var ks=Object.keys(extra);for(var i=0;i<ks.length;i++)headers[ks[i]]=extra[ks[i]]}
    var resp;
    try{resp=await host.http.request({platformId:PLUGIN_ID,authMode:authMode||"platform_cookie",request:{url:url,method:method||"GET",headers:headers,body:body||undefined,timeout:12}})}
    catch(e){var msg=asString(e&&e.message?e.message:e);var t=/timeout|timed out/i.test(msg);raiseError(t?"TIMEOUT":"NETWORK",t?"上游请求超时，请稍后重试":"网络请求失败，请检查网络后重试",{api:api})}
    var status=Number(resp&&(resp.status||resp.statusCode||0));
    var text=asString(resp&&(resp.bodyText||resp.body||""));
    if(status===401)raiseError("AUTH_REQUIRED","先在插件设置里登录"+PLATFORM_NAME,{api:api,httpStatus:"401"});
    if(status===403)raiseError("BLOCKED","平台暂时限制访问，登录后可能缓解",{api:api,httpStatus:"403",loginMayHelp:"true"});
    if(status===429)raiseError("RATE_LIMITED","请求过于频繁，请稍后再试",{api:api,httpStatus:"429"});
    if(status<200||status>=300)raiseError("UPSTREAM","平台接口返回异常状态",{api:api,httpStatus:status?String(status):"0"});
    return text;
  }
  function parseJson(api,text){try{return JSON.parse(text)}catch(e){raiseError("PARSE","平台返回数据无法解析",{api:api})}}
  function model(id,name,title,cover,viewers){return{userName:name||id,roomTitle:title||name||id,roomCover:cover||"",userHeadImg:cover||"",liveType:LIVE_TYPE,liveState:"1",userId:id,roomId:id,liveWatchedCount:String(viewers||0),biz:""}}
  function synthetic(id){var m=model(id,id,id,"",0);m.liveState="0";return m}
  function quality(roomId,url,headers){return[{cdn:"默认线路",qualitys:[{roomId:roomId,title:"原画",qn:10000,url:url,liveCodeType:/\.flv(\?|$)/i.test(url)?"flv":"m3u8",liveType:LIVE_TYPE,userAgent:UA,headers:headers||{"Referer":BASE+"/","Origin":BASE}}]}]}

  var API="https://apiv3.fansly.com/api/v1";
  function avatar(a){a=asObject(a);var av=asObject(a.avatar);var locs=av.locations||[];if(locs.length)return asString(asObject(locs[0]).location);return asString(a.avatarUrl||"")}
  function accountModel(a,stream){
    a=asObject(a);stream=asObject(stream);
    var id=firstNonEmpty([a.id,stream.accountId]);
    return model(id,firstNonEmpty([a.displayName,a.username,id]),firstNonEmpty([stream.title,a.username,id]),avatar(a),stream.viewerCount);
  }
  async function accountByName(name){
    var j=parseJson("account",await request("account",API+"/account?usernames="+encodeURIComponent(name)+"&ngsw-bypass=true"));
    var r=j&&j.response; if(r&&r.length)return r[0];
    return null;
  }
  async function channel(id){
    var j=parseJson("channel",await request("channel",API+"/streaming/channel/"+encodeURIComponent(id)+"?ngsw-bypass=true"));
    return asObject(j&&j.response);
  }
  var plugin={apiVersion:1,
    async getCategories(){return[{id:"all",title:"Fansly直播",icon:"",biz:"",subList:[{id:"following",parentId:"all",title:"关注在播",icon:"",biz:""}]}]},
    async getRooms(payload){
      var p=asObject(payload),page=positiveInt(p.page,1,100),pageSize=positiveInt(p.pageSize,20,100);
      var text;try{text=await request("following_online",API+"/streaming/followingstreams/online?ngsw-bypass=true")}catch(e){raiseError("AUTH_REQUIRED","先在插件设置里登录 Fansly，关注的主播开播会列在这里",{api:"following_online"})} 
      var j=parseJson("following_online",text);
      if(!j||j.success===false)raiseError("AUTH_REQUIRED","先在插件设置里登录 Fansly，关注的主播开播会列在这里",{api:"following_online"});
      var resp=asObject(j.response),agg=asObject(resp.aggregationData);
      var accounts=agg.accounts||resp.accounts||[];
      var streams={};(resp.streams||agg.streams||[]).forEach(function(s){s=asObject(s);streams[asString(s.accountId)]=asObject(s.stream||s)});
      var out=[];
      accounts.forEach(function(a){a=asObject(a);var ch=asObject(asObject(a.streaming).channel);var st=asObject(ch.stream||streams[asString(a.id)]);if(ch.status===2||st.status===2||st.id)out.push(accountModel(a,st))});
      var start=(page-1)*pageSize;return out.slice(start,start+pageSize);
    },
    async getRoomDetail(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);
      if(!id)raiseError("INVALID_ARGS","房间号格式不对",{field:"roomId"});
      if(!/^\d+$/.test(id)){var a=await accountByName(id);if(!a)return synthetic(id);id=asString(a.id);
        var ch=await channel(id);var m=accountModel(a,asObject(ch.stream));if(!ch.stream)m.liveState="0";return m;}
      var c=await channel(id);var mm=model(id,id,firstNonEmpty([asObject(c.stream).title,id]),"",asObject(c.stream).viewerCount);
      if(!c.stream||asObject(c.stream).status!==2)mm.liveState="0";return mm;
    },
    async getPlayback(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);
      if(!id)raiseError("INVALID_ARGS","房间号格式不对",{field:"roomId"});
      if(!/^\d+$/.test(id)){var a=await accountByName(id);if(!a)raiseError("NOT_FOUND","找不到这个主播",{api:"playback"});id=asString(a.id)}
      var c=await channel(id),st=asObject(c.stream);
      var url=firstNonEmpty([st.playbackUrl,c.playbackUrl]);
      if(!st.id&&!url)raiseError("NOT_LIVE","她没开播",{api:"playback",roomId:id});
      if(!url||st.access===false)raiseError("AUTH_REQUIRED","这间要登录/关注/订阅才能看，先在插件设置里登录 Fansly",{api:"playback",roomId:id});
      return quality(id,url);
    },
    async getLiveState(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);if(!id)return{liveState:"0"};
      try{if(!/^\d+$/.test(id)){var a=await accountByName(id);if(!a)return{liveState:"0"};id=asString(a.id)}
      var c=await channel(id);return{liveState:asObject(c.stream).status===2?"1":"0"}}catch(e){return{liveState:"0"}}
    },
    async search(payload){
      var p=asObject(payload),kw=asString(p.keyword).trim().replace(/^@/,"");if(!kw)return[];
      var a=await accountByName(kw);if(!a)return[];
      var c=await channel(asString(a.id));var m=accountModel(a,asObject(c.stream));
      if(asObject(c.stream).status!==2)m.liveState="0";return[m];
    },
    async resolveShare(payload){
      var p=asObject(payload),raw=firstNonEmpty([p.shareCode,p.shareText,p.text,p.url]);
      if(!raw)raiseError("INVALID_ARGS","缺少分享链接或房间号",{field:"shareCode"});
      var m=raw.match(/fansly\.com\/(?:live\/)?([A-Za-z0-9_]+)/i);if(!m)return null;return synthetic(m[1]);
    }
    ,async getDanmaku(){return{args:{},headers:null}}
  };
  globalThis.LiveParsePlugin=plugin;
})();
