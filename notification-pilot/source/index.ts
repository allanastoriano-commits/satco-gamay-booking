import webpush from "npm:web-push@3.6.7";
const base=Deno.env.get("SUPABASE_URL")!;
const service=Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const origin="https://allanastoriano-commits.github.io";
const subject=origin+"/satco-gamay-booking/notification-pilot/";
const headers={"apikey":service,"Authorization":"Bearer "+service,"Content-Type":"application/json"};
const labels:Record<string,string>={booking:"New seat booking",inquiry:"New passenger inquiry",cancellation:"Seat cancellation"};
async function db(path:string,method="GET",body?:unknown,prefer="return=representation"){
 const r=await fetch(base+"/rest/v1/"+path,{method,headers:{...headers,Prefer:prefer},body:body===undefined?undefined:JSON.stringify(body),signal:AbortSignal.timeout(8000)});
 if(!r.ok) throw Error("Database request failed");
 const t=await r.text(); return t?JSON.parse(t):null;
}
async function admin(req:Request){
 const auth=req.headers.get("Authorization"); if(!auth?.startsWith("Bearer ")) return null;
 const r=await fetch(base+"/auth/v1/user",{headers:{apikey:service,Authorization:auth},signal:AbortSignal.timeout(8000)});
 if(!r.ok)return null;
 const u=await r.json();
 if(typeof u.id!=="string"||! /^[a-f0-9-]{36}$/i.test(u.id))return null;
 const rows=await db("satco_admins?select=user_id&user_id=eq."+encodeURIComponent(u.id)+"&limit=1");
 return rows?.length?u.id:null;
}
async function keys(){
 let a=await db("satco_notify_pilot_keys?id=eq.1&select=public_key,private_key");
 if(!a.length){
  const k=webpush.generateVAPIDKeys();
  await db("satco_notify_pilot_keys?on_conflict=id","POST",{id:1,public_key:k.publicKey,private_key:k.privateKey},"resolution=ignore-duplicates,return=minimal");
  a=await db("satco_notify_pilot_keys?id=eq.1&select=public_key,private_key");
 }
 if(!a.length)throw Error("No keys");
 return {publicKey:a[0].public_key,privateKey:a[0].private_key};
}
function validEndpoint(e:unknown){
 if(typeof e!=="string"||e.length>2048)return false;
 try {const u=new URL(e);return u.protocol==="https:"&&u.hostname==="fcm.googleapis.com"&&!u.port&&!u.username&&!u.password&&!u.hash&&!u.search&&u.pathname.startsWith("/fcm/send/");} catch{return false}
}
function validSubscription(s:any){return validEndpoint(s?.endpoint)&&/^[-_A-Za-z0-9]{80,100}$/.test(s?.keys?.p256dh||"")&&/^[-_A-Za-z0-9]{20,25}$/.test(s?.keys?.auth||"");}
async function body(req:Request){
 const reader=req.body?.getReader();if(!reader)throw Error("Missing request");
 let size=0,raw="";const d=new TextDecoder();
 while(true){const {done,value}=await reader.read();if(done)break;size+=value.byteLength;if(size>8192){await reader.cancel();throw Error("Request too large");}raw+=d.decode(value,{stream:true});}
 return JSON.parse(raw+d.decode());
}
Deno.serve(async req=>{
 const cors={"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Headers":"authorization,apikey,content-type","Access-Control-Allow-Methods":"POST,OPTIONS","Vary":"Origin"};
 const respond=(data:unknown,status=200)=>new Response(JSON.stringify(data),{status,headers:{...cors,"Content-Type":"application/json","Cache-Control":"no-store"}});
 if(req.headers.get("Origin")!==origin)return respond({message:"Forbidden origin"},403);
 if(req.method==="OPTIONS")return new Response(null,{status:204,headers:cors});
 if(req.method!=="POST")return respond({message:"Method not allowed"},405);
 try{
  const user=await admin(req);if(!user)return respond({message:"SATCO admin access required"},403);
  let data:any;try{data=await body(req)}catch{return respond({message:"Invalid request"},400)}
  const filter="user_id=eq."+encodeURIComponent(user);
  if(data.action==="liveInbox"){
   const config=await db("satco_notify_live_config?id=eq.1&select=enabled");
   const events=await db("satco_notify_live_events?select=id,kind,seat_count,test,created_at,expanded_at,satco_notify_live_deliveries(state)&order=created_at.desc&limit=30");
   return respond({enabled:config?.[0]?.enabled===true,events:events.map((e:any)=>({
     id:e.id,kind:e.kind,seat_count:e.seat_count,test:e.test,created_at:e.created_at,queued:!e.expanded_at,
     accepted:e.satco_notify_live_deliveries.filter((d:any)=>d.state==="accepted").length,
     pending:e.satco_notify_live_deliveries.filter((d:any)=>["pending","sending"].includes(d.state)).length,
     failed:e.satco_notify_live_deliveries.filter((d:any)=>["failed","skipped"].includes(d.state)).length,
     devices:e.satco_notify_live_deliveries.length
   }))});
  }
  if(data.action==="deviceStatus"){
   if(!validEndpoint(data.endpoint))return respond({registered:false,liveEnabled:false});
   const rows=await db("satco_notify_pilot_devices?"+filter+"&endpoint=eq."+encodeURIComponent(data.endpoint)+"&select=live_enabled&limit=1");
   return respond({registered:rows.length>0,liveEnabled:rows?.[0]?.live_enabled===true});
  }
  if(data.action==="key"){const k=await keys();return respond({publicKey:k.publicKey})}
  if(data.action==="inbox")return respond({events:await db("satco_notify_pilot_events?"+filter+"&select=id,kind,created_at,push_accepted&order=created_at.desc&limit=30")});
  if(data.action==="subscribe"){
   const s=data.subscription;if(!validSubscription(s))return respond({message:"Use Chrome on Android for this pilot."},400);
   const devices=await db("satco_notify_pilot_devices?"+filter+"&select=endpoint,live_enabled&limit=10");
   if(devices.length>=5&&!devices.some((x:any)=>x.endpoint===s.endpoint))return respond({message:"Device limit reached"},409);
   await db("satco_notify_pilot_devices?on_conflict=endpoint","POST",{endpoint:s.endpoint,user_id:user,live_enabled:data.live===true||devices.some((d:any)=>d.endpoint===s.endpoint&&d.live_enabled===true),subscription:{endpoint:s.endpoint,keys:{p256dh:s.keys.p256dh,auth:s.keys.auth}},updated_at:new Date().toISOString()},"resolution=merge-duplicates,return=minimal");
   return respond({registered:true});
  }
  if(data.action==="unsubscribe"){
   if(!validEndpoint(data.endpoint))return respond({message:"Invalid endpoint"},400);
   await db("satco_notify_pilot_devices?"+filter+"&endpoint=eq."+encodeURIComponent(data.endpoint),"DELETE",undefined,"return=minimal");
   return respond({removed:true});
  }
  if(data.action==="send"){
   const kind=data.kind;
   if(typeof kind!=="string"||!Object.hasOwn(labels,kind))return respond({message:"Invalid test type"},400);
   const recent=await db("satco_notify_pilot_events?"+filter+"&created_at=gte."+encodeURIComponent(new Date(Date.now()-60000).toISOString())+"&select=id&limit=10");
   if(recent.length>=8)return respond({message:"Wait one minute before more test alerts."},429);
   const records=await db("satco_notify_pilot_events","POST",{user_id:user,kind});
   const id=records[0].id;
   const devices=await db("satco_notify_pilot_devices?"+filter+"&select=endpoint,subscription&limit=5");
   let accepted=0; if(devices.length){
    const k=await keys();
    for(const d of devices){
     if(!validSubscription(d.subscription)||d.endpoint!==d.subscription.endpoint)continue;
     try{
      await webpush.sendNotification(d.subscription,JSON.stringify({kind,id}),{vapidDetails:{subject,...k},TTL:300,timeout:5000});accepted++;
     }catch(e:any){if([404,410].includes(e?.statusCode))await db("satco_notify_pilot_devices?"+filter+"&endpoint=eq."+encodeURIComponent(d.endpoint),"DELETE",undefined,"return=minimal").catch(()=>{})}
    }
   }
   await db("satco_notify_pilot_events?"+filter+"&id=eq."+encodeURIComponent(id),"PATCH",{push_accepted:accepted},"return=minimal");
   return respond({stored:true,pushAccepted:accepted,registeredDevices:devices.length});
  }
  return respond({message:"Unknown action"},400);
 }catch{console.error("SATCO notification pilot request failed");return respond({message:"Pilot service temporarily unavailable"},503)}
});