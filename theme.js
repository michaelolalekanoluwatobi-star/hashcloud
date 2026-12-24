function hcTheme(l){document.documentElement.dataset.theme=l?"light":"dark";try{localStorage.setItem("hc_theme",l?"light":"dark")}catch(e){}var m=document.querySelector('meta[name="theme-color"]');if(m)m.content=l?"#eef2f8":"#03060f"}
try{if(localStorage.getItem("hc_theme")==="light")hcTheme(true)}catch(e){}
