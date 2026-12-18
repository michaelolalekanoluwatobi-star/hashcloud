// Client-side validation only. Supabase Auth is connected in Phase 2; nothing is sent anywhere yet.
const f=document.getElementById("auth-form"),s=f.dataset.mode==="signup";
f.addEventListener("submit",e=>{e.preventDefault();const d=new FormData(f),v=k=>String(d.get(k)||""),x={};
if(s&&v("name").trim().length<2)x.name="Enter your full name.";
if(!/^\S+@\S+\.\S+$/.test(v("email")))x.email="Enter a valid email address.";
if(v("password").length<8)x.password="Use at least 8 characters.";
if(s&&v("password")!==v("confirm"))x.confirm="Passwords do not match.";
if(s&&!d.get("terms"))x.terms="Accept the terms to continue.";
f.querySelectorAll(".err").forEach(n=>n.textContent=x[n.dataset.for]||"");
document.getElementById("note").textContent=Object.keys(x).length?"":"Form is valid, but sign-in is not connected yet (Phase 2). Nothing was submitted."});
