"""Les Mains du Chef. Génère la V4.3 depuis la V4.2 locale. Aucun téléversement."""
from pathlib import Path
import shutil, subprocess, datetime, re, sys

header = r'''#pragma once
#include <esp_partition.h>
#include <esp_timer.h>
#include <esp_sntp.h>
#include <time.h>
#include <atomic>

// Partition de données de huge_app uniquement. Aucun formatage ou effacement.
namespace LmcLog {
struct Ligne {
  uint32_t signature, rang, session, secondes, utc;
  int16_t temperature, signal;
  uint8_t sonde, id, version, reserve;
  uint32_t crc;
};
static_assert(sizeof(Ligne)==32 && offsetof(Ligne,crc)==28, "Format journal incompatible");
const uint32_t marque=0x33434D4C;
const esp_partition_t* zone=nullptr;
uint32_t fin=0, maximum=0, session=0, anomalies=0;
String etat="Non initialise";
bool actif=false;
std::atomic<bool> heureOK{false};
void synchro(struct timeval*){heureOK.store(true);}
uint32_t controle(const Ligne &l){
  uint32_t c=0xffffffff;
  auto p=reinterpret_cast<const uint8_t*>(&l);
  for(unsigned i=0;i<28;i++){
    c^=p[i];
    for(int k=0;k<8;k++) c=(c>>1)^((c&1)?0xedb88320u:0u);
  }
  return ~c;
}
bool valide(const Ligne& l,uint32_t index){
  return l.signature==marque && l.rang==index+1 && l.version==1 &&
         l.sonde>=1 && l.sonde<=5 && l.crc==controle(l);
}
bool vide(const Ligne& l){
  auto p=reinterpret_cast<const uint8_t*>(&l);
  for(unsigned i=0;i<sizeof(l);i++) if(p[i]!=255) return false;
  return true;
}
void arret(const char* cause){
  actif=false; etat=cause; Serial.print("[V4.3] Journal : "); Serial.println(cause);
}
void initialiser(){
  sntp_set_time_sync_notification_cb(synchro);
  configTzTime("CET-1CEST,M3.5.0,M10.5.0/3","pool.ntp.org","time.cloudflare.com");
  session=esp_random();
  zone=esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_DATA_SPIFFS,"spiffs");
  if(!zone || zone->address!=0x310000 || zone->size!=0xe0000 || zone->encrypted){
    arret("Partition incompatible, aucune ecriture"); return;
  }
  maximum=zone->size/sizeof(Ligne);
  Ligne bloc[32];
  bool trou=false;
  for(uint32_t i=0;i<maximum;i+=32){
    if(esp_partition_read(zone,i*sizeof(Ligne),bloc,sizeof(bloc))!=ESP_OK){
      arret("Erreur de lecture");return;
    }
    for(unsigned j=0;j<32;j++){
      auto &l=bloc[j];
      if(vide(l)){trou=true;continue;}
      if(trou || l.signature!=marque || l.rang!=i+j+1 || l.version!=1){
        arret("Donnees inconnues ou ecriture interrompue, journal protege");return;
      }
      if(!valide(l,i+j)) anomalies++;
      fin=i+j+1;
    }
    if(i%1024==0) delay(1);
  }
  Serial.printf("[V4.3] Journal au demarrage : %lu / %lu, invalides : %lu\n",
    (unsigned long)fin,(unsigned long)maximum,(unsigned long)anomalies);
  if(fin>=maximum){arret("Plein, export necessaire");return;}
  actif=true; etat="Actif";
}
void ajouter(const Releve& r){
  if(!actif || fin>=maximum) return;
  Ligne l{};
  l.signature=marque; l.rang=fin+1; l.session=session;
  l.secondes=esp_timer_get_time()/1000000ULL;
  time_t t=time(nullptr);
  if(heureOK.load() && t>1735689600 && t<4294967295LL) l.utc=(uint32_t)t;
  l.temperature=r.temperature; l.signal=r.rssi;
  l.sonde=r.sonde+1; l.id=r.numero; l.version=1; l.crc=controle(l);
  size_t adr=fin*sizeof(l);
  Ligne test;
  if(esp_partition_read(zone,adr,&test,sizeof(test))!=ESP_OK || !vide(test) ||
     esp_partition_write(zone,adr,&l,sizeof(l))!=ESP_OK ||
     esp_partition_read(zone,adr,&test,sizeof(test))!=ESP_OK || memcmp(&test,&l,sizeof(l))){
     arret("Ecriture non confirmee"); return;
  }
  fin++;
  if(fin==maximum) arret("Plein, export necessaire");
}
String resume(){
  String s="<div class='card'><b>Journal local · Simulation</b><p>";
  s+=etat; s+=" · "; s+=String(fin);s+=" / ";s+=String(maximum);
  s+=" emplacements</p>";
  if(anomalies){s+="Lignes invalides : ";s+=String(anomalies);s+="<br>";}
  s+=heureOK.load()?"Heure synchronisée · Paris":"Heure non synchronisée";
  s+="<p><a href='/journal'>Historique et export CSV</a></p></div>";
  return s;
}
void afficher(bool csv){
  String d=serveur.arg("jour"), filtre=serveur.arg("sonde");
  if(d.length() && d.length()!=10){serveur.send(400,"text/plain","Date invalide");return;}
  for(unsigned i=0;i<d.length();i++){
    if((i==4||i==7)?d[i]!='-':(d[i]<'0'||d[i]>'9')){
      serveur.send(400,"text/plain","Date invalide");return;
    }
  }
  if(filtre.length() && (filtre.length()!=1 || filtre[0]<'0'||filtre[0]>'5')){
    serveur.send(400,"text/plain","Sonde invalide");return;
  }
  int id=filtre.toInt();
  serveur.sendHeader("Cache-Control","no-store");
  if(csv) serveur.sendHeader("Content-Disposition","attachment; filename=LMC-simulation.csv");
  serveur.setContentLength(CONTENT_LENGTH_UNKNOWN);
  serveur.send(200,csv?"text/csv; charset=utf-8":"text/html; charset=utf-8","");
  String buf;buf.reserve(2048);
  if(csv) buf="\xEF\xBB\xBF" "Numero;Date_Paris;Heure_Paris;UTC_epoch;Session;Secondes_depuis_demarrage;Sonde;Temperature_C;RSSI_dBm;ID;Source\r\n";
  else {
    buf=R"WEB(<!doctype html><html lang="fr"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Journal · Les Mains du Chef</title>
<style>body{font:16px -apple-system,sans-serif;background:#f5f4ef;color:#153f35;margin:24px auto;padding:0 14px;max-width:760px}a{color:inherit}.card,form,table{background:white;border-radius:16px;padding:12px;margin:18px 0}input,select,button{padding:10px;font:inherit;border:1px solid #ccc;border-radius:10px;margin:5px}button{background:#153f35;color:white}table{width:100%;font-size:14px}td{padding:8px 2px;text-align:center;border-bottom:1px solid #eee}</style>
<a href="/">← Tableau de bord</a><h1>Journal des sondes</h1>)WEB";
    buf+=resume();
    buf+="<form action='/journal'>Jour à Paris <input type=date name=jour value='"+d+"'><select name=sonde>";
    for(int i=0;i<=5;i++){
      buf+="<option value='";buf+=String(i);buf+="'";if(id==i)buf+=" selected";
      buf+=">";if(i){buf+="Sonde 0";buf+=String(i);}else buf+="Toutes";buf+="</option>";
    }
    buf+="</select><br><button>Afficher</button><button formaction='/export.csv'>CSV Excel</button></form><p>100 derniers relevés au maximum. Le CSV inclut toutes les lignes filtrées. Laisse la date vide pour inclure les mesures sans heure.</p><table><tr><th>N°</th><th>Paris</th><th>Sonde</th><th>°C</th></tr>";
  }
  serveur.sendContent(buf);buf="";
  uint32_t nb=0;
  Ligne bloc[32];
  for(uint32_t a=0;a<fin;a+=32){
    uint32_t n=fin-a<32?fin-a:32;
    uint32_t base=csv?a:fin-a-n;
    if(esp_partition_read(zone,base*sizeof(Ligne),bloc,n*sizeof(Ligne))!=ESP_OK){
      arret("Lecture interrompue");serveur.client().stop();return;
    }
    for(uint32_t j=0;j<n;j++){
      uint32_t k=csv?j:n-1-j;
      Ligne &l=bloc[k];
      if(!valide(l,base+k) || (id && id!=l.sonde))continue;
      char date[16]={},heure[16]={};
      if(l.utc){
        time_t t=l.utc;struct tm tmParis{};
        localtime_r(&t,&tmParis);
        strftime(date,sizeof(date),"%Y-%m-%d",&tmParis);
        strftime(heure,sizeof(heure),"%H:%M:%S",&tmParis);
      }
      if(d.length() && d!=date) continue;
      String deg=String(l.temperature/100.0,2);deg.replace(".",",");
      char ligne[240];
      if(csv){
        snprintf(ligne,sizeof(ligne),"%lu;%s;%s;%s;S%08lX;%lu;%u;%s;%d;%u;SIMULATION\r\n",
          (unsigned long)l.rang,date,heure,l.utc?String(l.utc).c_str():"",
          (unsigned long)l.session,(unsigned long)l.secondes,(unsigned)l.sonde,deg.c_str(),(int)l.signal,(unsigned)l.id);
      }else{
        snprintf(ligne,sizeof(ligne),"<tr><td>%lu</td><td>%s<br>%s</td><td>0%u</td><td>%s</td></tr>",
          (unsigned long)l.rang,l.utc?date:"Sans heure",heure,(unsigned)l.sonde,deg.c_str());
      }
      buf+=ligne;nb++;
      if(buf.length()>1300){serveur.sendContent(buf);buf="";}
      if(!csv && nb>=100)break;
    }
    if(!csv && nb>=100)break;
    if(a%512==0)delay(1);
  }
  if(!csv){buf+="</table>";if(!nb)buf+="Aucun relevé pour ce filtre.";buf+="</html>";}
  if(buf.length())serveur.sendContent(buf);
  serveur.sendContent("");
}
void routes(){
  serveur.on("/journal",HTTP_GET,[](){afficher(false);});
  serveur.on("/export.csv",HTTP_GET,[](){afficher(true);});
}
}
'''

def generer(code):
    def edit(pattern, value):
        nonlocal code
        if len(re.findall(pattern,code))!=1:
            raise SystemExit("V4.2 inattendue. Aucune modification du projet source. Repère : "+pattern)
        code=re.sub(pattern,lambda m:value(m) if callable(value) else value,code)
    edit(r'WebServer\s+serveur\s*\(80\)\s*;',lambda m:m[0]+'\n#include "JournalLMC.h"\n')
    edit(r'serveur\.on\(\s*"/"\s*,\s*afficherPage\s*\);',lambda m:'LmcLog::routes();\n  '+m[0])
    edit(r'initialiserWifi\(\s*\)\s*;',lambda m:m[0]+'\n  LmcLog::initialiser();')
    edit(r's\.total\+\+;',lambda m:m[0]+'\n    LmcLog::ajouter(r);')
    edit(r'int\s+actives\s*=\s*0\s*;',lambda m:'page += LmcLog::resume();\n  '+m[0])
    edit(r'PASSERELLE V4\.2','PASSERELLE V4.3')
    return code.replace('V4.2','V4.3')

def main():
    root=Path.home()/'Documents/Les-Mains-du-Chef'
    src=root/'PasserelleV42'
    dst=root/'PasserelleV43'
    cli=Path('/Applications/Arduino IDE.app/Contents/Resources/app/lib/backend/resources/arduino-cli')
    board='esp32:esp32:esp32:UploadSpeed=115200,PartitionScheme=huge_app,DebugLevel=none'
    result=generer((src/'PasserelleV42.ino').read_text())
    if dst.exists():
        if not all((dst/name).is_file() and (dst/name).read_text()==data for name,data in [('PasserelleV43.ino',result),('JournalLMC.h',header)]):
            sys.exit('PasserelleV43 existe déjà avec un contenu différent. Rien écrasé.')
    else:
        backup=root/'Sauvegardes'/datetime.datetime.now().strftime('V4.2_%Y%m%d_%H%M%S')/'PasserelleV42'
        shutil.copytree(src,backup)
        for f in src.rglob('*'):
            if f.is_file() and f.read_bytes()!=(backup/f.relative_to(src)).read_bytes():
                sys.exit('Erreur de sauvegarde')
        print('Sauvegarde vérifiée',backup,flush=True)
        dst.mkdir()
        (dst/'JournalLMC.h').write_text(header)
        (dst/'PasserelleV43.ino').write_text(result)
    print('Compilation de',dst,flush=True)
    subprocess.run([str(cli),'compile','--fqbn',board,str(dst)],check=True)
    print('V4.3 compilée. Aucun téléversement effectué.')
if __name__=='__main__':main()
