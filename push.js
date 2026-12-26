// Turning phone notifications on/off and testing them (member app and admin page).
async function hcPush(on){const C=window.HC_CONFIG,say=m=>typeof toast==="function"?toast(m):alert(m);
try{if(!("serviceWorker" in navigator)||!("PushManager" in window))return say("On iPhone, add this page to your Home Screen and open it from that icon.");
await navigator.serviceWorker.register("sw.js");const reg=await navigator.serviceWorker.ready,old=await reg.pushManager.getSubscription();
if(old){await sb.rpc("remove_push_subscription",{p_endpoint:old.endpoint});await old.unsubscribe()}   // always start fresh with the current key
if(!on)return say("Phone notifications are off.");
if(!C.vapidKey)return say("The push key is missing from config.js.");
if(await Notification.requestPermission()!=="granted")return say("Blocked. Open iPhone Settings, Notifications, Hashcloud and allow them.");
const key=Uint8Array.from(atob(C.vapidKey.replace(/-/g,"+").replace(/_/g,"/")),c=>c.charCodeAt(0));
const j=(await reg.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:key})).toJSON();
const {error}=await sb.rpc("save_push_subscription",{p_endpoint:j.endpoint,p_p256dh:j.keys.p256dh,p_auth:j.keys.auth});
say(error?"Could not save. Has database update 019 been run?":"Phone notifications are on. Now tap Send test.")}catch(e){say("Could not turn on: "+e.message)}}
async function hcPushTest(){const C=window.HC_CONFIG;alert("After you tap OK, lock your phone. The test is sent in 8 seconds.");
await new Promise(r=>setTimeout(r,8000));
const r=await sb.functions.invoke("send-push",{body:{action:"test"}});let d=r.data;
if(r.error){let code="";try{code=(await r.error.context.json()).error}catch(e){}const st=r.error.context&&r.error.context.status;
return alert({keys_missing:"Supabase secrets VAPID_PUBLIC_KEY / VAPID_PRIVATE_KEY are missing.",keys_invalid:"The VAPID keys in Supabase are not valid. Paste them again."}[code]||(st===404?"The send-push function is not deployed.":st===401||st===403?"send-push refused the request. Deploy the new index.ts and turn Verify JWT off.":"send-push error "+(st||"(cannot reach it)")))}
if(d.publicKey!==C.vapidKey)return alert("Keys do not match: config.js and the Supabase secret VAPID_PUBLIC_KEY are different. Make them the same, then turn notifications on again.");
if(!d.devices)return alert("This account has no phone registered. Tap Turn on first.");
const bad=d.results.filter(x=>!x.ok);
alert((bad.length<d.results.length?"Sent. If nothing showed on your lock screen, check Focus / Do Not Disturb and iPhone Settings, Notifications, Hashcloud.":"Apple or Google refused it: "+bad.map(x=>x.code+" "+x.reason).join("; "))+(d.stuck?"\n\n"+d.stuck+" alerts are waiting unsent: the one-minute timer (hc-send-push) is not working.":""))}
if(typeof push==="function")push=hcPush;                        // member app
if(typeof adminPush==="function")adminPush=hcPush;              // admin page
new MutationObserver(()=>{const off=document.querySelector('#poff,[data-act="pushoff"]');if(off&&!document.getElementById("ptest")){const b=document.createElement("button");b.id="ptest";b.type="button";b.className=off.className;b.style.cssText=off.style.cssText;b.textContent="Send test";b.onclick=hcPushTest;off.after(b)}}).observe(document.body,{childList:true,subtree:true});
