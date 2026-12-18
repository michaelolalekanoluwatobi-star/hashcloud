// Shared header/footer, mobile menu, and membership plan rendering.
import {PLANS} from "./plans.js";
const page=document.body.dataset.page||"";
const L=[["index.html","Home","home"],["membership.html","Membership","membership"],["index.html#features","Features",""],["index.html#faq","FAQ",""]];
document.getElementById("site-header").innerHTML=`<header class="top"><nav class="nav glass" aria-label="Main"><a class="brand" href="index.html"><img src="assets/logos/logo.svg" alt=""/>HASH<b>CLOUD</b></a>
<div class="links" id="links">${L.map(([h,t,p])=>`<a href="${h}" class="${p===page?"on":""}">${t}</a>`).join("")}</div>
<div class="acts"><a class="btn hide-sm" href="login.html">Log in</a><a class="btn primary" href="signup.html">Sign up</a><button class="btn menu" id="menu" aria-label="Menu" aria-expanded="false">Menu</button></div></nav></header>`;
document.getElementById("site-footer").innerHTML=`<footer class="foot"><div class="glass"><a class="brand" href="index.html"><img src="assets/logos/logo.svg" alt=""/>HASH<b>CLOUD</b></a><p>HashCoin is an internal platform unit, not a cryptocurrency, and has no guaranteed cash value. Memberships are not investments and do not promise returns.</p><p>© ${new Date().getFullYear()} Hashcloud</p></div></footer>`;
const m=document.getElementById("menu");m.addEventListener("click",()=>{const o=document.getElementById("links").classList.toggle("open");m.setAttribute("aria-expanded",o)});
const el=document.getElementById("plans");
if(el)el.innerHTML=PLANS.map(p=>`<article class="card glass"><h3>${p.name}</h3><div class="price">$${p.usd}</div><div class="hp">${p.hp} HP</div><ul>${p.features.map(f=>`<li>${f}</li>`).join("")}</ul><a class="btn ${p.usd?"primary":""}" href="signup.html">${p.usd?"Sign up to upgrade":"Start free"}</a></article>`).join("");
