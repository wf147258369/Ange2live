(function(){
  "use strict";
  var PLUGIN_ID="live173_live", LIVE_TYPE="custom_live173_live", BASE="https://www.live173.com", PLATFORM_NAME="173live";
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

  // 173live (Taiwan). Room list is public HTML (Big5); entering a room
  // requires member login and points, handled by the site itself via
  // tk695.com form. Playback follows that form with the login cookie
  // and extracts the HLS/FLV the site returns for the account.
  var listCache=null;
  function parseList(html){
    var rooms=[],seen={};
    var re=/AID=(\d+)&FID=10000[^>]*TITLE='[^']*?\s([^'\s]+)\s[^']*'><img src='([^']+)'/g,m;
    while((m=re.exec(html))!==null){
      if(seen[m[1]])continue;seen[m[1]]=true;
      rooms.push({id:m[1],name:m[2],cover:m[3]});
    }
    if(!rooms.length){
      var re2=/CHATGO\('(\d+)'/g;
      while((m=re2.exec(html))!==null){if(seen[m[1]])continue;seen[m[1]]=true;
        rooms.push({id:m[1],name:"V"+m[1],cover:"https://kc437.com/A_PH/"+m[1]+"/3-135x135.jpg"})}
    }
    return rooms;
  }
  async function fetchList(){
    if(listCache&&Date.now()-listCache.at<60000)return listCache.rooms;
    var html=await request("room_list",BASE+"/index.phtml?FID=10000","GET",null,{"Accept":"text/html"});
    var rooms=parseList(html);
    if(!rooms.length)raiseError("INVALID_RESPONSE","173live 房间列表为空，请稍后重试",{api:"room_list"});
    listCache={at:Date.now(),rooms:rooms};return rooms;
  }
  function roomModel(r){return model(r.id,r.name,r.name,r.cover,0)}
  var plugin={apiVersion:1,
    async getCategories(){return[{id:"all",title:"173live",icon:"",biz:"",subList:[{id:"all",parentId:"all",title:"全部",icon:"",biz:""}]}]},
    async getRooms(payload){
      var p=asObject(payload),page=positiveInt(p.page,1,100),pageSize=positiveInt(p.pageSize,20,100);
      var rooms=await fetchList();var start=(page-1)*pageSize;
      return rooms.slice(start,start+pageSize).map(roomModel);
    },
    async getRoomDetail(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);
      if(!id||!/^\d+$/.test(id))raiseError("INVALID_ARGS","房间号格式不对",{field:"roomId"});
      try{var rooms=await fetchList();for(var i=0;i<rooms.length;i++)if(rooms[i].id===id)return roomModel(rooms[i])}catch(e){}
      return synthetic(id);
    },
    async getPlayback(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);
      if(!id||!/^\d+$/.test(id))raiseError("INVALID_ARGS","房间号格式不对",{field:"roomId"});
      var url=BASE+"/V4/index.phtml?ACTIONTYPE=4&MID=10000&ROOM="+id+"&AID="+id+"&FID=10000";
      var html=await request("enter_room",url,"GET",null,{"Accept":"text/html"});
      if(/up_logon|alert\(/.test(html)&&html.indexOf("tk695")!==-1&&/location\.href/.test(html))
        raiseError("AUTH_REQUIRED","进房要会员，先在插件设置里登录 173live（进房扣点）",{api:"enter_room",roomId:id});
      var m=html.match(/https?:\/\/[^"'\s]+\.(?:m3u8|flv)(?:\?[^"'\s]*)?/i);
      if(m)return quality(id,m[0]);
      var form=html.match(/action='(https:\/\/tk695\.com\/GO\/)'/i)||html.match(/action="(https:\/\/tk695\.com\/GO\/)"/i);
      if(form){
        var fields=[],fre=/name='([A-Z_]+)' value='([^']*)'/g,fm;
        while((fm=fre.exec(html))!==null)fields.push(encodeURIComponent(fm[1])+"="+encodeURIComponent(fm[2]));
        var body=fields.join("&");
        var html2=await request("enter_room_go",form[1],"POST",body,{"Accept":"text/html","Content-Type":"application/x-www-form-urlencoded"});
        var m2=html2.match(/https?:\/\/[^"'\s]+\.(?:m3u8|flv)(?:\?[^"'\s]*)?/i);
        if(m2)return quality(id,m2[0]);
        raiseError("AUTH_REQUIRED","没取到流，先在插件设置里登录 173live，确认点数够再进房",{api:"enter_room_go",roomId:id});
      }
      raiseError("AUTH_REQUIRED","进房要会员，先在插件设置里登录 173live（进房扣点）",{api:"enter_room",roomId:id});
    },
    async getLiveState(payload){
      var p=asObject(payload),id=firstNonEmpty([p.roomId,p.userId,p.id]);if(!id)return{liveState:"0"};
      try{var rooms=await fetchList();for(var i=0;i<rooms.length;i++)if(rooms[i].id===id)return{liveState:"1"}}catch(e){}
      return{liveState:"0"};
    },
    async search(payload){
      var p=asObject(payload),kw=asString(p.keyword).trim();if(!kw)return[];
      var rooms=await fetchList();
      return rooms.filter(function(r){return r.id.indexOf(kw)!==-1||r.name.indexOf(kw)!==-1}).map(roomModel);
    },
    async resolveShare(payload){
      var p=asObject(payload),raw=firstNonEmpty([p.shareCode,p.shareText,p.text,p.url]);
      if(!raw)raiseError("INVALID_ARGS","缺少分享链接或房间号",{field:"shareCode"});
      var m=raw.match(/(?:live173\.com|173live\.com)[^\d]*(\d{4,})/i);if(!m)return null;return synthetic(m[1]);
    }
    // The site only sets PHPSESSID, and it sets it for anonymous
    // visitors too, so the cookie name alone cannot prove login.
    // The host polls for PHPSESSID, then validateCredential fetches
    // the member page with the candidate cookie: anonymous sessions
    // get the login form (USER_PASSWORD + CHIMG inputs) embedded,
    // logged-in sessions do not. Only then does the host save it.
    ,async getCredentialStatus(){
      try{
        var html=await request("credential_status",BASE+"/index.phtml?PUT=up_bank&FID=10000","GET",null,{"Accept":"text/html"});
        var hasLoginForm=/USER_PASSWORD/.test(html)&&/CHIMG/.test(html);
        var isMemberPage=/PUT=up_bank|PUT=up_edit|PUT=mailbox/.test(html);
        // 已登录页可能仍带侧栏小登录框,不能只看登录表单;登出链接出现即真登录。
        var hasLogout=/PUT=[a-z_]*log(?:out|off)|log(?:out|off)\.phtml/i.test(html);
        // 会员专区页标记(匿名页没有):Member Center/Account Bank/
        // Personal Information,或账号栏 LV数字+[ 。会员页 HTML 里
        // 可能还带登录表单,不能只靠 hasLoginForm 否定(主人实测已登
        // 进会员专区底部还显示还没登录)。
        var hasMemberMark=/Member Center|Account Bank|Personal Information/i.test(html)||/LV\d{5,}\s*\[/.test(html);
        var loggedIn=hasLogout||hasMemberMark||(isMemberPage&&!hasLoginForm);
        return{state:loggedIn?"valid":"invalid",loggedIn:loggedIn,valid:loggedIn,
          status:loggedIn?"logged_in":"anonymous",
          message:loggedIn?"已登录":"还没登录，在插件设置里登录 173live 后自动保存"};
      }catch(e){
        return{state:"invalid",loggedIn:false,valid:false,status:"unknown",message:"登录状态查不到，请稍后重试"};
      }
    }
    ,async validateCredential(){
      return await plugin.getCredentialStatus();
    }
    ,async getDanmaku(){return{args:{},headers:null}}
  };
  globalThis.LiveParsePlugin=plugin;
})();
