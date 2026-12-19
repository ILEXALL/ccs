// Explicit server-side diagnostic only. Uses public example/address coordinates,
// never user traces. Run manually where TOMTOM_API_KEY is configured.
const {makeRequest,parseMatch,distance}=require('../lib/road-speed-limit');
async function check(label,coordinates) {
  const now=Date.now();
  const points=coordinates.map(([lng,lat],i)=>({lng,lat,at:now-(coordinates.length-1-i)*1000}));
  const request=makeRequest(points,process.env.TOMTOM_API_KEY);
  const response=await fetch(request.url,{method:'POST',headers:{'Content-Type':'application/json'},body:request.body,signal:AbortSignal.timeout(15000)});
  const data=await response.json().catch(()=>({}));
  const lastRoad=data.route?.[data.projectedPoints?.at(-1)?.properties?.routeIndex];
  const tail=lastRoad?.geometry?.coordinates?.at(-1);
  console.info('[tomtom-check]',JSON.stringify({label,httpStatus:response.status,
    routes:data.route?.length || 0,
    applicationResult:coordinates.length>=3 ? parseMatch(data,points,Date.now()).status : undefined,
    applicationReason:coordinates.length>=3 ? parseMatch(data,points,Date.now()).reason : undefined,
    geometryTailFromSampleMeters:tail ? Math.round(distance(tail,coordinates.at(-1))) : undefined,
    results:(data.route || []).slice(0,12).map(r=>({confidence:r.properties?.confidence,speedLimit:r.properties?.speedLimits})),
    matched:(data.projectedPoints || []).map(p=>p.properties?.snapResult)}));
}
function traceAlong(line,start) {
  const result=[];let walked=0,next=start;
  for(let i=1;i<line.length&&result.length<12;i++) {
    const a=line[i-1],b=line[i],length=distance(a,b);
    while(length>0&&next<=walked+length&&result.length<12) {
      const t=(next-walked)/length;
      result.push([a[0]+(b[0]-a[0])*t,a[1]+(b[1]-a[1])*t]);next+=15;
    }
    walked+=length;
  }
  return result;
}
async function main() {
  if(process.argv.includes('budget')) {
    const {db}=require('../lib/firebase-admin');
    const date=new Date().toISOString();
    const [day,month]=await Promise.all([
      db.collection('_road_speed_budget').doc(date.slice(0,10)).get(),
      db.collection('_road_speed_budget').doc(date.slice(0,7)).get()]);
    console.info('[tomtom-check]',JSON.stringify({dailyRequests:day.data()?.count || 0,
      monthlyRequests:month.data()?.count || 0,
      dailyCap:Number(process.env.TOMTOM_SPEED_LIMIT_DAILY_BUDGET || 1000),
      monthlyCap:Number(process.env.TOMTOM_SPEED_LIMIT_MONTHLY_BUDGET || 2500)}));
    return;
  }
  if(!process.env.TOMTOM_API_KEY){console.info('[tomtom-check] key missing');return;}
  const addresses=[];
  for(const address of ['Talsu soseja 39, Jurmala, Latvia','Brivibas iela 100, Riga, Latvia']) {
    const url=new URL('https://api.tomtom.com/search/2/geocode/'+encodeURIComponent(address)+'.json');
    url.search=new URLSearchParams({key:process.env.TOMTOM_API_KEY,limit:'1',countrySet:'LV'});
    const response=await fetch(url,{signal:AbortSignal.timeout(15000)});
    const data=await response.json().catch(()=>({}));
    console.info('[tomtom-check]',JSON.stringify({label:address,geocodeHttpStatus:response.status,found:!!data.results?.[0]?.position}));
    const p=data.results?.[0]?.position;
    if(p) {addresses.push(p);await check(address,[[p.lon-.0003,p.lat],[p.lon,p.lat],[p.lon+.0003,p.lat]]);}
  }
  if(addresses.length===2) {
    const url=new URL('https://api.tomtom.com/routing/1/calculateRoute/'+addresses.map(p=>`${p.lat},${p.lon}`).join(':')+'/json');
    url.search=new URLSearchParams({key:process.env.TOMTOM_API_KEY,travelMode:'car',traffic:'false',routeRepresentation:'polyline'});
    const response=await fetch(url,{signal:AbortSignal.timeout(15000)});
    const data=await response.json().catch(()=>({}));
    const line=(data.routes?.[0]?.legs || []).flatMap(l=>(l.points || []).map(p=>[p.longitude,p.latitude]));
    console.info('[tomtom-check]',JSON.stringify({routingHttpStatus:response.status,routePoints:line.length}));
    const length=line.reduce((sum,p,i)=>sum+(i?distance(line[i-1],p):0),0);
    for(const [label,start] of [['Kauguri road trace',30],['Jurmala-Riga route midpoint',length/2],['Riga road trace',Math.max(0,length-200)]]) {
      const trace=traceAlong(line,start);if(trace.length>=3)await check(label,trace);
    }
  }
}
main().catch(()=>{console.info('[tomtom-check] diagnostic request failed (details suppressed to protect credentials)');process.exitCode=1;});
