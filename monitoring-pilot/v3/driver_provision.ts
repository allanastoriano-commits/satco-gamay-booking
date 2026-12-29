// SATCO pilot accounts only. Server-side credentials never reach the browser.
// Real driver email identities and actual authentication deployment are deferred until live approval.
const origin = "https://satco-gamay-secure-monitoring-pilot.allan-astorian743687.chatgpt.site";
const cors = {"Access-Control-Allow-Origin":origin,"Access-Control-Allow-Headers":"authorization,apikey,content-type,x-client-info","Access-Control-Allow-Methods":"POST,OPTIONS","Vary":"Origin"};
const base = Deno.env.get("SUPABASE_URL")!;
const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const reply = (status:number,data:unknown) => new Response(JSON.stringify(data),{status,headers:{...cors,"Content-Type":"application/json","Cache-Control":"no-store"}});
const makePassword = () => "S!"+Array.from(crypto.getRandomValues(new Uint8Array(18)), b=>b.toString(16).padStart(2,"0")).join("");
const authHeaders = {apikey:service,Authorization:"Bearer "+service,"Content-Type":"application/json"};
Deno.serve(async (req:Request) => {
 if(req.method==="OPTIONS")return new Response(null,{status:204,headers:cors});
 if(req.method!=="POST")return reply(405,{error:"POST required"});
 if(req.headers.get("Origin")!==origin)return reply(403,{error:"Pilot origin required"});
 const caller=req.headers.get("Authorization")||"";
 if(!caller.startsWith("Bearer ")||!anon||!service||!base)return reply(401,{error:"Sign in required"});
 const call=async(action:string,payload:unknown={})=>fetch(base+"/rest/v1/rpc/satco_monitoring_pilot_management",{method:"POST",headers:{apikey:anon,Authorization:caller,"Content-Type":"application/json"},body:JSON.stringify({p_action:action,p_trip:null,p_payload:payload}),signal:AbortSignal.timeout(15000)});
 try{
   // Caller JWT is checked by PostgREST and database admin-only role guard, not user-supplied role claims.
   const gate=await call("drivers");
   if(!gate.ok)return reply(403,{error:"Pilot administrator only"});
   const listed=await gate.json();
   const body=await req.json();
   if(body.action==="reset"){
     const driver=listed.drivers.find((d:any)=>d.id===body.driverId&&d.active&&/^satco-pilot-driver-[a-f0-9]+@example[.]com$/.test(d.email));
     if(!driver)return reply(400,{error:"Only active newly created pilot drivers can reset passwords here"});
     const password=makePassword();
     const updated=await fetch(base+"/auth/v1/admin/users/"+encodeURIComponent(driver.id),{method:"PUT",headers:authHeaders,body:JSON.stringify({password}),signal:AbortSignal.timeout(15000)});
     if(!updated.ok)return reply(400,{error:"Unable to reset pilot account password"});
     return reply(200,{email:driver.email,password});
   }
   if(body.action!=="create")return reply(400,{error:"Invalid action"});
   if(listed.drivers.length>=12)return reply(400,{error:"Pilot driver limit reached"});
   const name=String(body.name||"").trim(),contact=String(body.contact||"").trim();
   if(!name||name.length>120||contact.length>40)return reply(400,{error:"Enter a pilot driver name and optional contact"});
   const email="satco-pilot-driver-"+crypto.randomUUID().replaceAll("-","").slice(0,16)+"@example.com";
   const password=makePassword();
   const created=await fetch(base+"/auth/v1/admin/users",{method:"POST",headers:authHeaders,body:JSON.stringify({email,password,email_confirm:true,app_metadata:{satco_pilot_driver:"true"},user_metadata:{display_name:name}}),signal:AbortSignal.timeout(15000)});
   if(!created.ok)return reply(400,{error:"Unable to create a new pilot-only account"});
   const account=await created.json();
   if(!account.id)return reply(503,{error:"Account creation response incomplete"});
   const enrolled=await call("create_driver",{driverId:account.id,name,contact});
   if(!enrolled.ok){
     // Compensate only the exact identity just created, never an existing user.
     await fetch(base+"/auth/v1/admin/users/"+encodeURIComponent(account.id),{method:"DELETE",headers:authHeaders,signal:AbortSignal.timeout(15000)}).catch(()=>{});
     return reply(400,{error:"Pilot enrollment failed; no driver activated"});
   }
   return reply(200,{email,password,driverId:account.id});
 }catch{return reply(503,{error:"Pilot account operation unavailable; do not retry repeatedly"});}
});
