import webpush from "npm:web-push@3.6.7";
const base=Deno.env.get("SUPABASE_URL")!;
const service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const subject="https://allanastoriano-commits.github.io/satco-gamay-booking/notification-pilot/";
const headers={"apikey":service,"Authorization":"Bearer "+service,"Content-Type":"application/json"};
async function db(path:string,method="GET",body?:unknown,prefer="return=representation"){
 const r=await fetch(base+"/rest/v1/"+path,{method,headers:{...headers,Prefer:prefer},body:body===undefined?undefined:JSON.stringify(body),signal:AbortSignal.timeout(8000)});
 if(!r.ok)throw Error("Database operation failed");
 const t=await r.text();return t?JSON.parse(t):null;
}
function validEndpoint(e:unknown){
 if(typeof e!=="string"||e.length>2048)return false;
 try{const u=new URL(e);return u.protocol==="https:"&&u.hostname==="fcm.googleapis.com"&&!u.port&&!u.username&&!u.password&&!u.hash&&!u.search&&u.pathname.startsWith("/fcm/send/")}catch{return false}
}
function validSub(s:any){return validEndpoint(s?.endpoint)&&/^[-_A-Za-z0-9]{80,100}$/.test(s?.keys?.p256dh||"")&&/^[-_A-Za-z0-9]{20,25}$/.test(s?.keys?.auth||"")}
async function auth(req:Request){
 const token=req.headers.get("x-satco-notify-token")||"";
 if(!/^[0-9a-f]{64}$/.test(token))return false;
 const rows=await db("satco_notify_live_config?id=eq.1&select=token_hash");
 const expected=rows?.[0]?.token_hash||"";
 const hash=Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",new TextEncoder().encode(token)))).map(b=>b.toString(16).padStart(2,"0")).join("");
 let diff=expected.length^hash.length;
 for(let i=0;i<hash.length;i++)diff|=hash.charCodeAt(i)^(expected.charCodeAt(i)||0);
 return diff===0;
}
async function finish(d:any, state:string){
 const terminal=state!=="pending";
 const value={state,claim_token:null,lease_until:null,finished_at:terminal?new Date().toISOString():null,available_at:terminal?new Date().toISOString():new Date(Date.now()+Math.pow(2,d.attempts)*60000).toISOString()};
 await db("satco_notify_live_deliveries?id=eq."+encodeURIComponent(d.delivery_id)+"&claim_token=eq."+encodeURIComponent(d.claim_token)+"&state=eq.sending","PATCH",value,"return=minimal");
}
Deno.serve(async req=>{
 const respond=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers:{"Content-Type":"application/json","Cache-Control":"no-store"}});
 if(req.method!=="POST")return respond({message:"Method not allowed"},405);
 try{
  if(!await auth(req))return respond({message:"Forbidden"},403);
  const jobs=await db("rpc/satco_notify_live_claim","POST",{p_limit:10});
  if(!jobs?.length)return respond({claimed:0,accepted:0});
  const k=await db("satco_notify_pilot_keys?id=eq.1&select=public_key,private_key");
  if(!k?.length)throw Error("Notification keypair unavailable");
  let accepted=0;
  await Promise.all(jobs.map(async (d:any)=>{
   const filter="endpoint=eq."+encodeURIComponent(d.endpoint)+"&user_id=eq."+encodeURIComponent(d.user_id);
   try{
    const [a,devices]=await Promise.all([db("satco_admins?select=user_id&user_id=eq."+encodeURIComponent(d.user_id)+"&limit=1"),db("satco_notify_pilot_devices?"+filter+"&select=subscription,live_enabled&limit=1")]);
    const sub=devices?.[0]?.subscription;
    if(!a?.length||!devices?.length||(!d.test&&!devices[0].live_enabled)||!validSub(sub)||sub.endpoint!==d.endpoint){await finish(d,"skipped");return}
    if(!["booking","inquiry","cancellation"].includes(d.kind)){await finish(d,"failed");return}
    const payload=JSON.stringify({kind:d.kind,id:d.event_id,seatCount:d.seat_count,mode:d.test?"test":"live"});
    await webpush.sendNotification(sub,payload,{vapidDetails:{subject,publicKey:k[0].public_key,privateKey:k[0].private_key},TTL:86400,timeout:6000});
    await finish(d,"accepted");accepted++;
   }catch(e:any){
    if([404,410].includes(e?.statusCode)){
     await finish(d,"skipped").catch(()=>{});
     await db("satco_notify_pilot_devices?"+filter,"DELETE",undefined,"return=minimal").catch(()=>{});
    }else await finish(d,d.attempts>=4?"failed":"pending").catch(()=>{});
   }
  }));
  return respond({claimed:jobs.length,accepted});
 }catch{console.error("SATCO notification worker request failed");return respond({message:"Worker temporarily unavailable"},503)}
});