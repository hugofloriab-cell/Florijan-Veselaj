// Les Mains du Chef - V2, essai local, une XIAO simulée
#include <Arduino.h>
#include <WiFi.h>
#include <WebServer.h>
#include <WiFiManager.h>
#include <NimBLEDevice.h>
#include <ESPmDNS.h>
#include <esp_system.h>

// BEGIN TEST
struct Mesure { uint8_t id; int16_t cent; int rssi; uint32_t t; };
struct Journal {
  Mesure m[120]{};
  unsigned pos=0, n=0, total=0, sauts=0;
  bool push(Mesure v){
    if(n){
      Mesure p=m[(pos+119)%120];
      uint8_t diff=uint8_t(v.id-p.id);
      if(!diff) return false;
      if(diff!=1) ++sauts;
    }
    m[pos]=v; pos=(pos+1)%120; if(n<120) ++n;
    ++total; return true;
  }
  bool stale(uint32_t now) const {
    return n && now-m[(pos+119)%120].t>=30000;
  }
};
bool decode(const std::string& s, Mesure& v){
  if(s.size()!=6) return false;
  auto d=reinterpret_cast<const uint8_t*>(s.data());
  if(d[0]!=0x40 || d[1]!=0 || d[3]!=2) return false;
  v.id=d[2]; v.cent=int16_t(d[4]|(d[5]<<8)); return true;
}
// END TEST
Journal journal;
QueueHandle_t inbox;
WebServer web(80);
bool scanning=false;
class Ecoute : public NimBLEScanCallbacks {
  void onResult(const NimBLEAdvertisedDevice* a) override {
    if(a->getName()!="LMC-SIM-01") return;
    Mesure v{};
    if(!decode(a->getServiceData(NimBLEUUID((uint16_t)0xFCD2)),v)) return;
    v.rssi=a->getRSSI(); v.t=millis();
    xQueueSend(inbox,&v,0);
  }
} ecoute;

const char page[] PROGMEM=R"PAGE(<!doctype html><html lang="fr"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Les Mains du Chef</title>
<style>
body{background:#f6f4eb;color:#153e37;font:16px system-ui;margin:24px auto;max-width:620px;padding:0 16px}
h1{font:32px Georgia}section{border-radius:24px;background:#12463d;color:white;padding:22px}
small{letter-spacing:1px}strong{font-size:52px;display:block;margin:16px 0}
#etat{color:#aff2ce}#etat.bad{color:#ffd184}h2{font-size:18px;margin-top:30px}
table{width:100%;border-collapse:collapse;font-variant-numeric:tabular-nums}
th,td{text-align:right;padding:10px 0;border-bottom:1px solid #d9dfd9}th:first-child,td:first-child{text-align:left}
</style><h1>Les Mains du Chef</h1><section><small>LMC-SIM-01 · SIMULATION</small>
<strong id="temp">—</strong><div id="etat">Connexion…</div></section>
<p id="info"></p><h2>Derniers relevés simulés</h2>
<table><thead><tr><th>Il y a</th><th>ID</th><th>°C</th><th>dBm</th></tr></thead><tbody id="rows"></tbody></table>
<script>
const el=id=>document.getElementById(id),fmt=x=>(x/100).toFixed(2).replace('.',',');
async function refresh(){
 const ac=new AbortController(),timer=setTimeout(()=>ac.abort(),4500);
 try{
 const r=await fetch('/api',{cache:'no-store',signal:ac.signal});
 if(!r.ok)throw Error();
 const j=await r.json(),v=j.data[0];
 el('temp').textContent=v?fmt(v[2])+' °C':'—';
 el('etat').className=j.state==='OK'?'':'bad';
 el('etat').textContent=j.state+(v?' · dernier relevé il y a '+v[0]+' s':'');
 el('info').textContent=j.total+' relevés reçus · '+j.gaps+' sauts de compteur';
 el('rows').innerHTML=j.data.map(([t,i,c,b])=>'<tr><td>'+t+' s</td><td>'+i+'</td><td>'+fmt(c)+'</td><td>'+b+'</td></tr>').join('');
 }catch(e){el('etat').className='bad';el('etat').textContent='Passerelle inaccessible';el('temp').textContent='—'}
 finally{clearTimeout(timer);setTimeout(refresh,2000)}
}refresh();
</script></html>)PAGE";

void api(){
 uint32_t now=millis();
 String json; json.reserve(4600);
 json="{\"state\":\"";
 json+=!scanning?"Scan arrêté":!journal.n?"En attente":journal.stale(now)?"Sonde silencieuse":"OK";
 json+="\",\"total\":";json+=journal.total;json+=",\"gaps\":";json+=journal.sauts;json+=",\"data\":[";
 for(unsigned i=0;i<journal.n;i++){
   auto &v=journal.m[(journal.pos+119-i)%120];
   char line[64];
   snprintf(line,sizeof(line),"%s[%lu,%u,%d,%d]",i?",":"",(unsigned long)((now-v.t)/1000),unsigned(v.id),int(v.cent),v.rssi);
   json+=line;
 }
 json+="]}";web.sendHeader("Cache-Control","no-store");web.send(200,"application/json",json);
}
void setup(){
 Serial.begin(115200);delay(1800);
 Serial.println("Passerelle V2 - SIMULATION");
 WiFi.mode(WIFI_STA);
 char key[17];
 snprintf(key,sizeof(key),"%08lX%08lX",(unsigned long)esp_random(),(unsigned long)esp_random());
 {
   WiFiManager wm;
   wm.setDebugOutput(false);
   wm.setConnectTimeout(18);
   wm.setConfigPortalTimeout(300);
   Serial.printf("Si configuration requise : Les-Mains-du-Chef / code temporaire %s\n",key);
   if(!wm.autoConnect("Les-Mains-du-Chef",key)){
     Serial.println("Wi-Fi indisponible. Relance par EN.");return;
   }
 }
 WiFi.setAutoReconnect(true);
 Serial.print("Tableau : http://");Serial.println(WiFi.localIP());
 if(MDNS.begin("lmc-passerelle")) MDNS.addService("http","tcp",80);
 web.on("/",[](){web.send_P(200,"text/html; charset=utf-8",page);});
 web.on("/api",api);web.begin();
 inbox=xQueueCreate(32,sizeof(Mesure));
 if(!inbox){Serial.println("Erreur memoire");return;}
 NimBLEDevice::init("");
 auto scan=NimBLEDevice::getScan();
 scan->setScanCallbacks(&ecoute,true);scan->setActiveScan(false);
 scan->setInterval(100);scan->setWindow(60);scan->setMaxResults(0);
 scanning=scan->start(0);
 Serial.println(scanning?"Scan actif":"Erreur scan");
}
void loop(){
 if(!inbox){delay(100);return;}
 Mesure v;
 while(xQueueReceive(inbox,&v,0)==pdTRUE){
   if(journal.push(v)) Serial.printf("SIM | ID %u | %.2f C | %d dBm | total %u\n",unsigned(v.id),v.cent/100.0,v.rssi,journal.total);
 }
 static bool stale=false;
 if(stale!=journal.stale(millis())){
   stale=!stale;Serial.println(stale?"ALERTE 30 s":"Reprise");
 }
 web.handleClient();delay(3);
}
