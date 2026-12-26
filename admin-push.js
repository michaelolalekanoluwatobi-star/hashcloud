SEC.push(["alerts","Phone alerts",["support","finance","admin","super_admin"]]);
S.alerts=async()=>`<div class="rc glass"><b>Alerts on this phone</b><p class="note">New support tickets, live chat requests, identity checks, withdrawals, payments and trader applications. On iPhone, add this admin page to your Home Screen first and turn alerts on from there.</p><div class="ra"><button class="b p" data-act="pushon">Turn on</button><button class="b" data-act="pushoff">Turn off</button></div></div>`;
async function adminPush(on){const C=window.HC_CONFIG,say=m=>typeof toast==="function"?toast(m):alert(m);try{
if(!("serviceWorker" in navigator)||!("PushManager" in window))return say("Open this from the Home Screen icon to use alerts.");
await navigator.serviceWorker.register("sw.js");const reg=await navigator.serviceWorker.ready,old=await reg.pushManager.getSubscription();
if(!on){if(old){await sb.rpc("remove_push_subscription",{p_endpoint:old.endpoint});await old.unsubscribe()}return say("Alerts are off.")}
if(!C.vapidKey)return say("The push key is missing from config.js.");if(await Notification.requestPermission()!=="granted")return say("Permission was not given.");
const key=Uint8Array.from(atob(C.vapidKey.replace(/-/g,"+").replace(/_/g,"/")),c=>c.charCodeAt(0)),sub=old||await reg.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:key}),j=sub.toJSON();
const {error}=await sb.rpc("save_push_subscription",{p_endpoint:j.endpoint,p_p256dh:j.keys.p256dh,p_auth:j.keys.auth});say(error?"Could not save. Has database update 019 been run?":"Alerts are on.")}catch(e){say("Could not change alerts.")}}
ACT.pushon=()=>adminPush(true);ACT.pushoff=()=>adminPush(false);
