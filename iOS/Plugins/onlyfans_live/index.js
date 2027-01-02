(function(){
  "use strict";
  var PLUGIN_ID="onlyfans_live", LIVE_TYPE="custom_onlyfans_live", BASE="https://onlyfans.com", PLATFORM_NAME="OnlyFans";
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

  // OnlyFans 私有接口需 sign/time/app-token 签名头，签名规则公开仓库
  // DATAHOARDERS/dynamic-rules 实时拉取，规则变了不用改插件。
  // 只播主人账号能看的，付费订阅不绕。
  var rulesCache=null;
  // canonical SHA-1 (public domain style)
  function sha1hex(s){
    var utf8=unescape(encodeURIComponent(s));
    function rotl(n,b){return(n<<b)|(n>>>(32-b))}
    var words=[];for(var i=0;i<utf8.length;i++)words[i>>2]|=utf8.charCodeAt(i)<<(24-(i%4)*8);
    var bitLen=utf8.length*8;words[bitLen>>5]|=0x80<<(24-(bitLen%32));
    words[((bitLen+64>>9)<<4)+15]=bitLen;
    var h0=0x67452301,h1=0xEFCDAB89,h2=0x98BADCFE,h3=0x10325476,h4=0xC3D2E1F0;
    var w=new Array(80);
    for(var block=0;block<words.length;block+=16){
      for(var i=0;i<16;i++)w[i]=words[block+i]|0;
      for(var i=16;i<80;i++)w[i]=rotl(w[i-3]^w[i-8]^w[i-14]^w[i-16],1);
      var a=h0,b=h1,c=h2,d=h3,e=h4;
      for(var i=0;i<80;i++){
        var f,k;
        if(i<20){f=(b&c)|(~b&d);k=0x5A827999}
        else if(i<40){f=b^c^d;k=0x6ED9EBA1}
        else if(i<60){f=(b&c)|(b&d)|(c&d);k=0x8F1BBCDC}
        else{f=b^c^d;k=0xCA62C1D6}
        var temp=(rotl(a,5)+f+e+k+w[i])|0;
        e=d;d=c;c=rotl(b,30);b=a;a=temp;
      }
      h0=(h0+a)|0;h1=(h1+b)|0;h2=(h2+c)|0;h3=(h3+d)|0;h4=(h4+e)|0;
    }
    function hex(n){var s="";for(var i=7;i>=0;i--)s+="0123456789abcdef".charAt((n>>>(i*4))&15);return s}
    return hex(h0)+hex(h1)+hex(h2)+hex(h3)+hex(h4);
  }
  async function rules(){
    if(rulesCache)return rulesCache;
    var text=await request("sign_rules","https://raw.githubusercontent.com/DATAHOARDERS/dynamic-rules/main/onlyfans.json","GET",null,null,"none");
    rulesCache=parseJson("sign_rules",text);return rulesCache;
  }
  async function api(apiName,path){
    var r=await rules();
    var time=String(Date.now());
    var msg=r.static_param+"\n"+time+"\n"+path+"\n0";
    var hash=sha1hex(msg);
    var checksum=Number(r.checksum_constant||0);
    var idx=r.checksum_indexes||[],consts=r.checksum_constants||[];
    for(var i=0;i<idx.length;i++)checksum+=hash.charCodeAt(idx[i])+(consts[i]||0);
    var sign=String(r.format).replace("{}",hash).replace("{:x}",Math.abs(checksum).toString(16));
    var headers={"sign":sign,"time":time,"app-token":asString(r.app_token),"x-bc":"x","Accept":"application/json"};
    var text=await request(apiName,BASE+path,"GET",null,headers);
    return parseJson(apiName,text);
  }
  function streamModel(s){
    s=asObject(s);var u=asObject(s.user||s.author);
    var id=firstNonEmpty([s.id,s.streamId]);
    return model(id,firstNonEmpty([u.name,u.username,id]),firstNonEmpty([s.title,s.description,u.username,id]),
      firstNonEmpty([s.thumb,s.thumbnail,u.avatar]),s.viewersCount||s.viewers);
  }
  function findM3u8(obj,depth){
    if(depth>6||!obj)return"";
    if(typeof obj==="string")return /\.m3u8/.test(obj)?obj:"";
    if(typeof obj==="object"){var ks=Object.keys(obj);
      var pref=["hlsSource","hls","playbackUrl","source","url"];
      for(var p=0;p<pref.length;p++){var v=obj[pref[p]];if(typeof v==="string"&&/\.m3u8/.test(v))return v}
      for(var i=0;i<ks.length;i++){var r=findM3u8(obj[ks[i]],depth+1);if(r)return r}}
    return"";
  }
  async function feed(){
    var paths=["/api2/v2/streams/feed?limit=50","/api2/v2/streams/active?limit=50"];
    var lastErr=null;
    for(var i=0;i<paths.length;i++){
      try{var j=await api("streams_feed",paths[i]);
        var list=Array.isArray(j)?j:(j.list||j.streams||asObject(j.data).list||[]);
        if(list&&list.length)return list;
        if(list)return list;
      }catch(e){lastErr=e}
    }
    if(lastErr)throw lastErr;return[];
  }
  var plugin={apiVersion:1,
    async getCategories(){return[{id:"all",title:"OnlyFans直播",icon:"",biz:"",subList:[{id:"feed",parentId:"all",title:"正在直播",icon:"",biz:""}]}]},
    async getRooms(payload){
      var p=asObject(payload),page=positiveInt(p.page,1,100),pageSize=positiveInt(p.pageSize,20,100);
      var list=await feed();
      if(!list.length)raiseError("AUTH_REQUIRED","没列到直播，先在插件设置里登录 OnlyFans 再试",{api:"streams_feed"});
      var start=(page-1)*pageSize;
      return list.slice(start,start+pageSize).map(streamModel).filter(function(m){return m.roomId});
    },
    async getRoomDetail(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);
      if(!id)raiseError("INVALID_ARGS","房间号格式不对",{field:"roomId"});
      try{var list=await feed();for(var i=0;i<list.length;i++)if(asString(asObject(list[i]).id)===id)return streamModel(list[i])}catch(e){}
      return synthetic(id);
    },
    async getPlayback(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);
      if(!id)raiseError("INVALID_ARGS","房间号格式不对",{field:"roomId"});
      var j=await api("stream_detail","/api2/v2/streams/"+encodeURIComponent(id));
      var url=findM3u8(j,0);
      if(!url)raiseError("AUTH_REQUIRED","这间要订阅/登录才能看，先在插件设置里登录 OnlyFans",{api:"stream_detail",roomId:id});
      return quality(id,url);
    },
    async getLiveState(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);if(!id)return{liveState:"0"};
      try{var j=await api("stream_active","/api2/v2/streams/"+encodeURIComponent(id)+"/active");
        return{liveState:(j&&(j.active||j.isActive||j.id))?"1":"0"}}catch(e){return{liveState:"0"}}
    },
    async search(payload){
      var p=asObject(payload),kw=asString(p.keyword).trim().toLowerCase();if(!kw)return[];
      var list=await feed();
      return list.map(streamModel).filter(function(m){return(m.userName+" "+m.roomTitle).toLowerCase().indexOf(kw)!==-1});
    },
    async resolveShare(payload){
      var p=asObject(payload),raw=firstNonEmpty([p.shareCode,p.shareText,p.text,p.url]);
      if(!raw)raiseError("INVALID_ARGS","缺少分享链接或房间号",{field:"shareCode"});
      var m=raw.match(/onlyfans\.com\/([A-Za-z0-9_\.]+)/i);if(!m)return null;return synthetic(m[1]);
    }
    ,async getDanmaku(){return{args:{},headers:null}}
  };
  globalThis.LiveParsePlugin=plugin;
})();
