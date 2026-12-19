// Legacy TomTom Snap to Roads. No country defaults or average-speed substitution.
const crypto=require('node:crypto');
const unknown=(reason,retryAfterSeconds=5)=>({status:'unavailable',reason,retryAfterSeconds});
const finite=n=>typeof n==='number'&&Number.isFinite(n);
const angle=(a,b)=>Math.abs(((a-b+540)%360)-180);
const reliableHeading=p=>finite(p.heading)&&p.heading>=0&&p.heading<360&&finite(p.headingAccuracy)&&p.headingAccuracy>=0&&p.headingAccuracy<=20;
function distance(a,b){const r=Math.PI/180,p=(b[1]-a[1])*r,q=(b[0]-a[0])*r;return 12742000*Math.asin(Math.min(1,Math.sqrt(Math.sin(p/2)**2+Math.cos(a[1]*r)*Math.cos(b[1]*r)*Math.sin(q/2)**2)));}
function bearing(a,b){const r=Math.PI/180,d=(b[0]-a[0])*r;return (Math.atan2(Math.sin(d)*Math.cos(b[1]*r),Math.cos(a[1]*r)*Math.sin(b[1]*r)-Math.sin(a[1]*r)*Math.cos(b[1]*r)*Math.cos(d))/r+360)%360;}
function validTrace(points,now){
 return Array.isArray(points)&&points.length>=3&&points.length<=12&&points.every((p,i)=>p&&['lat','lng','at','speed','accuracy','speedAccuracy'].every(k=>finite(p[k]))&&
  Math.abs(p.lat)<=85&&Math.abs(p.lng)<=180&&p.mocked===false&&p.speed>=0&&p.speed<=100&&p.accuracy>=0&&p.accuracy<=25&&p.speedAccuracy>=0&&p.speedAccuracy<=2&&
  now-p.at>=0&&now-p.at<=30000&&(!i||(p.at>points[i-1].at&&p.at-points[i-1].at<=10000&&distance([p.lng,p.lat],[points[i-1].lng,points[i-1].lat])<=100*(p.at-points[i-1].at)/1000+30)))&&
  now-points.at(-1).at<=5000&&points.at(-1).at-points[0].at>=2000&&points.at(-1).speed>=2;
}
function makeRequest(points,key){
 const url=new URL('https://api.tomtom.com/snapToRoads/1');
 url.search=new URLSearchParams({key,vehicleType:'PassengerCar',measurementSystem:'metric',offroadMargin:'20',fields:'{projectedPoints{geometry{coordinates},properties{routeIndex,snapResult}},route{geometry{coordinates},properties{id,elementType,confidence,speedLimits{value,unit,type}}}}'});
 return {url,body:JSON.stringify({points:points.map(p=>({type:'Feature',geometry:{type:'Point',coordinates:[p.lng,p.lat]},properties:{...(reliableHeading(p)?{heading:p.heading}:{}),timestamp:new Date(p.at).toISOString()}}))})};
}
function limitKmh(value){
 if(!value||value.type!=='Maximum'||!Number.isInteger(value.value)||value.value<=0||value.condition||value.conditions||value.conditional)return null;
 const n=value.unit==='kmph'?value.value:value.unit==='mph'?value.value*1.609344:null;
 return n!==null&&n<=250?n:null;
}
// A road can be split at an intersection. Only join consecutive, connected
// pieces with the same maximum, traversed in order and in the same direction.
function continuousLimit(route,recent,n) {
 for(let i=1;i<recent.length;i++) {
  const prev=recent[i-1].properties.routeIndex,next=recent[i].properties.routeIndex;
  if(prev===next)continue;
  if(next!==prev+1)return false;
  const a=route[prev].geometry?.coordinates,b=route[next].geometry?.coordinates;
  if(!Array.isArray(a)||!Array.isArray(b)||a.length<2||b.length<2||
     ![a.at(-2),a.at(-1),b[0],b[1]].every(xy=>Array.isArray(xy)&&xy.length===2&&xy.every(finite)&&Math.abs(xy[0])<=180&&Math.abs(xy[1])<=85)||
     distance(a.at(-1),b[0])>1||distance(a.at(-2),a.at(-1))<1||distance(b[0],b[1])<1||
     angle(bearing(a.at(-2),a.at(-1)),bearing(b[0],b[1]))>15)return false;
 }
 return recent.every(point=>limitKmh(route[point.properties.routeIndex].properties.speedLimits)===n);
}
function parseMatch(data,points,now){
 if(!Array.isArray(data?.route)||!Array.isArray(data.projectedPoints)||data.projectedPoints.length!==points.length)return unknown('unmatched');
 const recent=data.projectedPoints.slice(-3),inputs=points.slice(-3);
 for(let i=0;i<3;i++){
  const p=recent[i],xy=p.geometry?.coordinates,index=p.properties?.routeIndex,road=data.route[index];
  if(p.properties?.snapResult!=='Matched'||!Number.isInteger(index)||!Array.isArray(xy)||xy.length!==2||!xy.every(finite)||Math.abs(xy[0])>180||Math.abs(xy[1])>85||
   !road||road.properties?.elementType!=='Road'||!finite(road.properties.confidence)||road.properties.confidence<.8||road.properties.confidence>1||
   distance(xy,[inputs[i].lng,inputs[i].lat])>10)return unknown('ambiguous');
 }
 const b=recent[2].geometry.coordinates;
 const baseline=data.projectedPoints.map((p,i)=>({p,i})).reverse().find(({p,i})=>p.properties?.snapResult==='Matched'&&Array.isArray(p.geometry?.coordinates)&&distance(p.geometry.coordinates,b)>=10&&distance([points[i].lng,points[i].lat],[points.at(-1).lng,points.at(-1).lat])>=10);
 if(!baseline)return unknown('direction',5);
 const a=baseline.p.geometry.coordinates;
 const direction=bearing(a,b);
 if(reliableHeading(inputs[2])&&angle(direction,inputs[2].heading)>25)return unknown('direction',5);
 const road=data.route[recent[2].properties.routeIndex],p=road.properties,n=limitKmh(p.speedLimits);
 if(n===null||typeof p.id!=='string'||!p.id)return unknown('missing_limit');
 // Lower scores need three agreeing samples and a consistent measured course.
 const roads=recent.map(point=>data.route[point.properties.routeIndex].properties);
 if(roads.some(road=>road.confidence<.95)) {
  if(!continuousLimit(data.route,recent,n))return unknown('ambiguous');
  const rawDirection=bearing([points[baseline.i].lng,points[baseline.i].lat],[points.at(-1).lng,points.at(-1).lat]);
  if(angle(direction,rawDirection)>25)return unknown('direction',5);
 }
 const geometry=road.geometry?.coordinates;
 if(geometry!==undefined&&(!Array.isArray(geometry)||geometry.length<2||geometry.length>2048||
  geometry.some(xy=>!Array.isArray(xy)||xy.length!==2||!xy.every(finite)||Math.abs(xy[0])>180||Math.abs(xy[1])>85)))return unknown('provider_response');
 if(p.id.length>256)return unknown('provider_response');
 const last=points.at(-1),expiresAt=last.at+12000;
 if(now>=expiresAt)return unknown('stale');
 return {status:'available',kilometersPerHour:n,source:'TomTom',roadId:p.id,sampleAt:last.at,validUntil:expiresAt,latitude:last.lat,longitude:last.lng,heading:direction,roadGeometry:geometry,geometryScope:'travelled',applicabilityVerified:true,unambiguousMatch:true};
}
function createHandler({authenticate,reserve,fetchImpl=fetch,key=()=>process.env.TOMTOM_API_KEY,now=Date.now,report=details=>console.info('[road-speed]',JSON.stringify(details))}){
 const cache=new Map();let unavailableUntil=0;
 return async(req,res)=>{
  // Log only the outcome, never tokens, coordinates, road IDs, users or traces.
  const started=now();
  const finish=(code,value,providerStatus)=>{
   report({status:value.status,reason:value.reason||'matched',httpStatus:code,
    ...(providerStatus?{providerStatus}:{}),durationMs:Math.max(0,now()-started)});
   return res.status(code).json(value);
  };
  res.setHeader('Cache-Control','no-store');
  if(req.method!=='POST')return finish(405,unknown('method'));
  try{
   const uid=await authenticate(req);if(!uid)return finish(401,unknown('authentication',60));
   const time=now(),points=req.body?.points;
   if(!validTrace(points,time))return finish(400,unknown('gps_quality'));
   if(!key())return finish(200,unknown('not_configured',300));
   if(time<unavailableUntil)return finish(200,unknown('provider_unavailable',60));
   const hash=crypto.createHash('sha256').update(uid+JSON.stringify(points)).digest('hex'),cached=cache.get(hash);
   if(cached?.until>time)return finish(200,cached.value);
   const slot=await reserve(uid,time);
   if(!slot)return finish(429,unknown('rate_limited',300));
   if(slot.retryAfterSeconds)return finish(200,unknown('cooldown',slot.retryAfterSeconds));
   const request=makeRequest(points,key());
   const response=await fetchImpl(request.url,{method:'POST',headers:{'Content-Type':'application/json'},body:request.body,signal:AbortSignal.timeout(4000)});
   if(!response.ok){unavailableUntil=time+60000;return finish(200,unknown('provider_unavailable',60),response.status);}
   const raw=await response.text();if(raw.length>1000000)return finish(200,unknown('provider_response'));
   const result=parseMatch(JSON.parse(raw),points,now());
   for(const[k,v]of cache)if(v.until<=time)cache.delete(k);
   if(cache.size>=128)cache.delete(cache.keys().next().value);
   cache.set(hash,{until:time+5000,value:result});return finish(200,result);
  }catch{return finish(200,unknown('unavailable',5));}
 };
}
module.exports={validTrace,makeRequest,parseMatch,limitKmh,createHandler,distance,angle};

function createAuthenticate(admin,db){return async req=>{
 const bearer=req.headers.authorization||'';if(!bearer.startsWith('Bearer '))return null;
 let token;try{token=await admin.auth().verifyIdToken(bearer.slice(7),true);}catch{return null;}
 const profile=(await db.collection('users').doc(token.uid).get()).data();
 return profile&&!profile.deleted&&!profile.banned?token.uid:null;
};}
function createReserve(db,env=process.env){return (uid,now)=>db.runTransaction(async tx=>{
 const date=new Date(now).toISOString(), user=db.collection('_road_speed_limits').doc(uid),
  day=db.collection('_road_speed_budget').doc(date.slice(0,10)),month=db.collection('_road_speed_budget').doc(date.slice(0,7));
 const [u,d,m]=await Promise.all([tx.get(user),tx.get(day),tx.get(month)]),state=d.data()||{};
 const budget=Math.max(0,Math.min(100000,Number(env.TOMTOM_SPEED_LIMIT_DAILY_BUDGET??1000)||0));
 const monthly=Math.max(0,Math.min(2500,Number(env.TOMTOM_SPEED_LIMIT_MONTHLY_BUDGET??2500)||0));
 if((state.count||0)>=budget||(m.data()?.count||0)>=monthly)return false;
 // Network jitter can put consecutive five-second polls just inside the
 // previous window. Charge the early call to its scheduled slot so the
 // allowance cannot accumulate or increase the sustained request rate.
 const due=(u.data()?.lastAt||0)+5000;
 const globalDue=(state.lastAt||0)+250;
 if(now<due-1000||now<globalDue)
  return {retryAfterSeconds:Math.ceil((Math.max(due,globalDue)-now)/1000)};
 tx.set(user,{lastAt:Math.max(now,due)});tx.set(day,{count:(state.count||0)+1,lastAt:now});tx.set(month,{count:(m.data()?.count||0)+1});return true;
});}
module.exports.createAuthenticate=createAuthenticate;
module.exports.createReserve=createReserve;
