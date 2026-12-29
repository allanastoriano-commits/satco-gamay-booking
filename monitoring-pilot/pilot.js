"use strict";
const $=id=>document.getElementById(id);
const expected=document.body.dataset.role;
const cfg=window.SATCO_PILOT_CONFIG;
const escapeHTML=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
let client=null,session=null,tripId=null,selected=[],snapshot=null,busy=false,refreshToken=0,tripListToken=0,modeDraft=null;
let photoUrls=[];
const staff=expected!=="passenger";
const say=s=>{$("status").textContent=s};
function clearPhotos(){photoUrls.forEach(u=>URL.revokeObjectURL(u));photoUrls=[]}
async function rpc(action,payload={},id=tripId){const {data,error}=await client.rpc("satco_monitoring_pilot_action",{p_action:action,p_trip:id,p_payload:payload});if(error)throw new Error(error.message);return data}
function hide(){refreshToken++;tripListToken++;modeDraft=null;tripId=null;session=null;clearPhotos();$("content").replaceChildren();$("dashboard").hidden=true;$("login").hidden=false}
async function signOut(){hide();if(client)await client.auth.signOut({scope:"local"})}
function details(){return {name:$("name")?.value.trim()||"",contact:$("contact")?.value.trim()||"",pickup:$("pickup")?.value.trim()||"",destination:$("destination")?.value.trim()||""}}
function dataDetails(){return '<label for="name">Passenger name (optional)</label><input id="name" maxlength="120"><div class="row"><div><label for="contact">Cellphone (optional)</label><input id="contact" maxlength="40"></div><div><label for="pickup">Pick-up (optional)</label><input id="pickup" maxlength="160"></div></div><label for="destination">Destination (optional)</label><input id="destination" maxlength="160">'}
async function validateSession(){const result=await rpc("session",{},null);if(result.role!==expected)throw new Error("This account is not authorized for this page.");session=result;$("login").hidden=true;$("dashboard").hidden=false;await loadTrips()}
function renderMode(res){
 const mode=$("mode");
 if(!$("modeSelect")){
   mode.innerHTML='<label for="modeSelect">Public booking mode (all pilot trips)</label><select id="modeSelect"><option value="on">Enabled</option><option value="off">Monitoring only</option></select><div class="actions"><button type="button" id="saveMode" disabled>Save booking mode</button></div><p id="modeHelp" class="muted" aria-live="polite"></p><div id="tripOverview"></div>';
   $("modeSelect").onchange=()=>{const choice=$("modeSelect").value==="on";modeDraft=choice===($("mode").dataset.saved==="on")?null:choice;updateModeControl()};
   $("saveMode").onclick=saveMode;
 }
 mode.dataset.saved=res.publicBookingOpen?"on":"off";
 if(modeDraft===res.publicBookingOpen)modeDraft=null;
 updateModeControl();
 const overview=$("tripOverview"), heading=document.createElement("h2");
 heading.textContent="All trip monitoring";overview.replaceChildren(heading);
 for(const t of res.trips){const item=document.createElement("p");item.textContent=t.label+" • "+stateLabel(t.state)+" • "+t.onBoard+" on board • "+t.boarded+" boarded • "+t.photos+" photos";overview.append(item)}
}
function updateModeControl(){
 if(!$("modeSelect"))return;
 const saved=$("mode").dataset.saved==="on";
 $("modeSelect").value=(modeDraft??saved)?"on":"off";
 $("modeSelect").disabled=busy;
 $("saveMode").disabled=busy||modeDraft===null||modeDraft===saved;
 $("modeHelp").textContent=modeDraft!==null&&modeDraft!==saved?"Unsaved change. Click Save booking mode.":("Current saved setting: "+(saved?"Enabled":"Monitoring only")+".");
}
async function saveMode(){
 if(busy||modeDraft===null)return;
 const desired=modeDraft;
 busy=true;tripListToken++;refreshToken++;updateModeControl();
 try{
   const result=await rpc("mode",{open:desired},null);
   if(result?.ok!==true)throw new Error("The server did not confirm the change.");
   const verified=await rpc("trips",{},null);
   if(verified.publicBookingOpen!==desired)throw new Error("The saved mode could not be verified. Please try again.");
   modeDraft=null;
   await loadTrips();
   say("Booking mode saved: "+(desired?"Enabled":"Monitoring only")+".");
 }catch(e){say("Booking mode not confirmed: "+e.message);await loadTrips().catch(()=>{})}
 finally{busy=false;updateModeControl()}
}
function stateLabel(state){return ({scheduled:"Scheduled",in_progress:"In progress",completed:"Completed"})[state]||state}
async function loadTrips(){
 const token=++tripListToken,res=await rpc("trips",{},null);
 if(token!==tripListToken||!session)return;
 const previous=tripId;
 $("trip").replaceChildren();
 for(const t of res.trips){const o=document.createElement("option");o.value=t.id;o.textContent=t.label+" • "+new Date(t.departureAt).toLocaleString("en-PH",{timeZone:"Asia/Manila"});$("trip").append(o)}
 if(res.trips.some(t=>t.id===previous))$("trip").value=previous;
 tripId=$("trip").value||null;
 if(expected==="administrator")renderMode(res);
 if(tripId)await loadSnapshot();else $("content").textContent="No pilot trips assigned.";
}
async function loadSnapshot(){const token=++refreshToken,id=tripId;const data=await rpc("snapshot",{},id);if(token!==refreshToken||id!==tripId||!session)return;snapshot=data;selected=[];render()}
function render(){clearPhotos();const s=snapshot;$("tripStatus").textContent=stateLabel(s.tripState)+" • "+(s.tripState!=="scheduled"?"Public booking closed for this trip":s.publicBookingOpen?"Public booking enabled":"Monitoring only — public booking paused");
const states=Object.fromEntries(s.seats.map(x=>[x.seat,x.status]));const seatmap='<div class="seats">'+Array.from({length:14},(_,i)=>i+2).map(n=>'<button type="button" data-seat="'+n+'" class="seat '+(states[n]||"")+'" '+((!staff&&(states[n]||s.tripState!=="scheduled"||!s.publicBookingOpen))||s.tripState==="completed"?"disabled":"")+'>'+n+'</button>').join("")+'</div>';
let html='<section><h2>'+ (staff?"Trip seating":"Book seats")+'</h2>';
if(staff)html+='<div class="stats"><div><strong>'+s.seats.filter(x=>x.status==="reserved").length+'</strong>Reserved</div><div><strong>'+s.onBoard+'</strong>On board</div><div><strong>'+s.boarded+'</strong>Total boarded</div></div><p>Total alighted: '+s.alighted+'</p>';
if(staff||s.publicBookingOpen&&s.tripState==="scheduled")html+=seatmap;
if(s.tripState==="scheduled"&&(staff||s.publicBookingOpen)) html+='<p class="muted">Select up to five available seats for a reservation.</p><div id="names"></div>'+ (staff?dataDetails().replace('<label for="name">Passenger name (optional)</label><input id="name" maxlength="120">',""):'<label for="contact">Cellphone (optional)</label><input id="contact" maxlength="40"><label for="pickup">Pick-up (optional)</label><input id="pickup" maxlength="160"><label for="destination">Destination (optional)</label><input id="destination" maxlength="160">')+'<div class="actions"><button id="book">Reserve selected seats</button>'+(staff?'<button class="secondary" id="start">Start trip</button>':"")+'</div>';
if(!staff&&(!s.publicBookingOpen||s.tripState!=="scheduled"))html+='<p>Public booking is unavailable for this trip.</p>';
if(staff&&s.tripState==="in_progress") html+=dataDetails()+'<div class="actions"><button id="board">Board selected seats</button><button id="alight" class="secondary">Alight selected seats</button></div>';
html+='</section>';
if(s.tripState!=="completed")html+='<section><h2>Cancellation</h2><label for="code">Booking number</label><input id="code" placeholder="Pilot booking number"><div class="actions"><button class="danger" id="cancelCode">Cancel using booking number</button>'+(expected==="administrator"?'<button class="danger" id="cancelSeat">Cancel selected seat</button>':"")+'</div></section>';
if(staff&&s.tripState==="in_progress")html+='<section><h2>Checkpoint photo evidence</h2><label for="location">Location (required)</label><input id="location" maxlength="160"><label for="photo">Sample image (required)</label><input id="photo" type="file" accept="image/jpeg,image/png,image/webp"><label for="remarks">Remarks</label><textarea id="remarks" maxlength="500"></textarea><div class="actions"><button id="checkpoint">Save photo & passenger count</button><button id="finish" class="secondary">Complete trip</button></div></section>';
if(staff)html+='<section><h2>Trip activity</h2><div id="events"></div></section>';
$("content").innerHTML=html;
function namesFields(){if(!$("names"))return;const old=Object.fromEntries([...document.querySelectorAll("[data-passenger]")].map(v=>[v.dataset.passenger,v.value]));$("names").innerHTML=selected.map(n=>'<label for="name'+n+'">Seat '+n+' passenger name '+(staff?"(optional)":"(required)")+'</label><input maxlength="120" data-passenger="'+n+'" id="name'+n+'" value="'+escapeHTML(old[n]||"")+'">').join("")}
document.querySelectorAll("[data-seat]").forEach(b=>b.onclick=()=>{const n=Number(b.dataset.seat);selected=selected.includes(n)?selected.filter(x=>x!==n):[...selected,n];b.classList.toggle("selected",selected.includes(n));namesFields()});
const bind=(id,fn)=>{if($(id))$(id).onclick=fn};
bind("book",()=>perform("book",{seats:selected,names:selected.map(n=>$("name"+n)?.value.trim()||""),...details()}));
bind("start",()=>perform("start"));bind("board",()=>perform("board",{seats:selected,...details()}));bind("alight",()=>perform("alight",{seats:selected}));
bind("cancelCode",()=>perform("cancel_code",{code:$("code").value.trim()}));bind("cancelSeat",()=>perform("cancel_seat",{seats:selected}));bind("finish",()=>perform("finish"));
bind("checkpoint",checkpoint);
if(staff){const events=$("events");const token=refreshToken;for(const e of s.events||[]){const row=document.createElement("div");row.className="event";const head=document.createElement("strong");head.textContent=e.event_type+" • "+e.actor_role;const p=document.createElement("p");p.textContent=new Date(e.created_at).toLocaleString("en-PH",{timeZone:"Asia/Manila"})+" • "+(e.details.location||"")+" • "+e.details.onBoard+" on board • "+e.details.boarded+" boarded";row.append(head,p);events.append(row);if(e.photo_path)client.storage.from("satco-monitoring-pilot-proof").download(e.photo_path).then(({data,error})=>{if(data&&!error&&token===refreshToken&&session){const url=URL.createObjectURL(data);photoUrls.push(url);const im=document.createElement("img");im.src=url;im.alt="Checkpoint photo";row.append(im)}})}}
}
async function perform(action,payload={},id=tripId){if(busy)return;busy=true;tripListToken++;refreshToken++;updateModeControl();document.querySelectorAll("#dashboard button").forEach(b=>b.disabled=true);try{const result=await rpc(action,payload,id);say(result.bookingCode?"Reserved. Booking number: "+result.bookingCode:"Saved.");await loadTrips()}catch(e){say(e.message);await loadTrips().catch(()=>{})}finally{busy=false;updateModeControl();$("refresh").disabled=false;$("logout").disabled=false}}
async function checkpoint(){if(busy)return;const file=$("photo").files[0],location=$("location").value.trim(),remarks=$("remarks").value.trim(),ext={"image/jpeg":"jpg","image/png":"png","image/webp":"webp"}[file?.type];if(!file||!ext||file.size>10485760||!location)return say("Enter a location and select a JPEG, PNG or WebP sample photo under 10 MB.");busy=true;try{const path=tripId+"/"+session.userId+"/"+crypto.randomUUID()+"."+ext;const {error}=await client.storage.from("satco-monitoring-pilot-proof").upload(path,file,{contentType:file.type,upsert:false});if(error)throw new Error(error.message);const result=await rpc("checkpoint",{location,photo:path,remarks});say("Checkpoint recorded.");await loadTrips()}catch(e){say(e.message)}finally{busy=false}}
async function boot(){if(!cfg?.url||!cfg?.key){say("Pilot database not deployed or configured. Do not enter credentials yet.");$("loginForm").querySelector("button").disabled=true;return}client=window.supabase.createClient(cfg.url,cfg.key,{auth:{storageKey:"satco-monitoring-pilot-"+expected,detectSessionInUrl:false}});$("loginForm").onsubmit=async e=>{e.preventDefault();try{const {error}=await client.auth.signInWithPassword({email:$("email").value.trim(),password:$("password").value});$("password").value="";if(error)throw new Error(error.message);await validateSession();say("Signed in to "+expected+" pilot.")}catch(err){await signOut();say(err.message)}};$("logout").onclick=()=>signOut();$("trip").onchange=()=>{if(busy)return;tripId=$("trip").value;loadSnapshot().catch(e=>say(e.message))};$("refresh").onclick=()=>{if(!busy)loadTrips().catch(e=>say(e.message))};const {data}=await client.auth.getSession();if(data.session)try{await validateSession()}catch(e){await signOut();say(e.message)};setInterval(async()=>{if(!session||busy||modeDraft!==null||document.hidden||selected.length||document.activeElement?.matches("input,textarea,select")||[...document.querySelectorAll("#content input,#content textarea")].some(el=>el.value))return;try{await loadTrips()}catch(e){say("Refresh failed: "+e.message);if(/denied|sign-in|authorized|JWT/i.test(e.message))await signOut()}},15000)}
boot().catch(e=>say(e.message));
