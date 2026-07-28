# Log técnico completo: configurações, mecânica dos protocolos, problemas e correções

Este documento tem profundidade máxima de propósito: não só "o que quebrou e
como corrigimos", mas **como cada peça funciona por dentro** — formato de
pacote, o que cada linha de config realmente faz no kernel, e o comando
exato usado em cada diagnóstico. Para o passo a passo de uso, veja
[README.md](../README.md); para arquitetura de redundância futura, veja
[ARCHITECTURE.md](ARCHITECTURE.md).

**Resultado final confirmado**: uma instância EC2 na AWS (`sa-east-1`,
`10.0.1.85`) acessa `http://10.4.0.2:30080/` — um `Service` Kubernetes tipo
`NodePort` dentro de um cluster LKE Enterprise na Akamai (`br-gru`) — através
de um túnel IPsec Site-to-Site, sem esse serviço estar exposto publicamente
em nenhum momento.

---

## 1. Topologia completa

```
AWS sa-east-1                                    Akamai br-gru
┌────────────────────────────┐                  ┌─────────────────────────────────┐
│ VPC 10.0.0.0/16             │                  │ VPC 10.4.0.0/14                 │
│                             │                  │                                  │
│  EC2 test (10.0.1.85)       │                  │  strongSwan gw                  │
│    route table:             │   IKEv1 + ESP    │   eth0 172.233.21.44 (pública)  │
│    10.0.0.0/16 -> local     │◄─ (UDP 500/4500)─►│   eth1 10.4.0.10 (VPC)          │
│    0.0.0.0/0    -> IGW      │                  │   ip_forward=1                  │
│    10.4.0.0/14  -> VGW ─────┼──┐               │   iptables nat POSTROUTING:     │
│                             │  │               │     MASQUERADE 10.0.0.0/16      │
│  Virtual Private Gateway ◄──┼──┘               │       -> 10.4.0.0/14            │
│  (vgw-0a44a2f5a1e31ae31)    │                  │                        │        │
│   route propagation ativa    │                  │                        ▼        │
│   no route table da subnet   │                  │  LKE Enterprise (2 nós)         │
│                             │                  │   10.4.0.2, 10.4.0.3            │
│  Customer Gateway            │                  │   nginx x2 replicas             │
│  (aponta pro IP público      │                  │   Service NodePort :30080       │
│   172.233.21.44)             │                  │   (fixo, sem LoadBalancer)      │
│                             │                  │                                  │
│  VPN Connection              │                  │   Firewall (Cloud Firewall):    │
│  (vpn-03fa95fa16d034601)     │                  │    DROP por padrão, libera só:  │
│   tunnel1: 18.228.37.122 UP  │                  │    kubelet/Calico/NodePort/     │
│   tunnel2: 52.67.58.178 DOWN │                  │    IPENCAP/VXLAN da VPC         │
│   static_routes_only=true    │                  │                                  │
└────────────────────────────┘                  └─────────────────────────────────┘
```

## 2. Configuração final anotada

### 2.1 `/etc/swanctl/swanctl.conf` (gateway Linode)

```
connections {
    aws-tunnel1 {
        version = 1                    # força IKEv1 (AWS oferece v1 e v2; v1 é o que
                                        # o "Generic Vendor" da AWS documenta melhor)
        local_addrs  = 172.233.21.44   # IP público do gateway - identidade IKE local
        remote_addrs = 18.228.37.122   # IP público do túnel 1 da AWS
        proposals = aes128-sha1-modp1024  # algoritmo de criptografia da FASE 1 (IKE_SA):
                                        #   aes128 = AES-CBC com chave de 128 bits
                                        #   sha1   = HMAC-SHA1 para integridade/autenticação
                                        #   modp1024 = grupo Diffie-Hellman 2 (1024 bits) -
                                        #     define o tamanho do primo usado na troca de
                                        #     chaves DH que deriva o segredo compartilhado
        rekey_time = 28800s            # renegocia a IKE_SA a cada 8h (valor exigido pela AWS)
        encap = yes                    # ver seção 3.5 - força ESP dentro de UDP/4500
        local  { auth = psk; id = 172.233.21.44 }   # autenticação por chave pré-compartilhada,
        remote { auth = psk; id = 18.228.37.122 }   # "id" = como cada lado se identifica no IKE

        children {
            aws-tunnel1 {
                local_ts  = 10.4.0.0/14   # "traffic selector": que tráfego local entra no túnel
                remote_ts = 10.0.0.0/16   # e que tráfego remoto é aceito vindo por ele
                esp_proposals = aes128-sha1-modp1024  # algoritmo da FASE 2 (CHILD_SA/ESP) -
                                        # mesma sintaxe da fase 1, mas essa criptografa os
                                        # pacotes de dados de verdade, não só a negociação
                life_time = 3600s      # renegocia a CHILD_SA (ESP) a cada 1h
                start_action = start   # inicia a conexão assim que o swanctl carrega o config
                dpd_action = restart   # Dead Peer Detection: se o peer parar de responder,
                                        # reinicia a conexão em vez de só derrubar
            }
        }
    }
}

secrets {
    ike-aws-tunnel1 {
        id-1 = 172.233.21.44   # PSK é indexado pelo PAR de identidades (local, remoto) -
        id-2 = 18.228.37.122   # charon usa isso pra achar o segredo certo ao autenticar
        secret = "<PSK gerado pela AWS>"
    }
}
```

### 2.2 `/etc/ipsec.conf` (gateway Linode) — precisa existir mesmo vazio

```
config setup
```

Ver problema #3.10 pra explicação completa de por que isso é necessário mesmo
usando `swanctl` para tudo.

### 2.3 Regras de firewall do node pool LKE (`linode/network.tf`)

Estado final, com o motivo de cada uma:

| Regra | Protocolo | Porta(s) | Origem | Por quê |
|---|---|---|---|---|
| kubelet healthz | TCP | 10250, 10256 | `192.168.128.0/17`, VPC | control plane consulta saúde do kubelet em cada nó |
| wireguard/kubectl-proxy | UDP | 51820 | `192.168.128.0/17`, VPC | túnel usado por `kubectl proxy`/`exec`/`logs` |
| Calico BGP | TCP | 179 | `192.168.128.0/17`, VPC | Calico propaga rotas de pod entre nós via BGP |
| Calico Typha | TCP | 5473 | `192.168.128.0/17`, VPC | cache/proxy do datastore do Calico |
| NodePort range | TCP+UDP | 30000-32767 | `192.168.255.0/24`, VPC | onde o `Service` `NodePort` (30080) escuta |
| **IPENCAP** (problema #3.3) | protocolo 4 | — | `192.168.128.0/17`, VPC | encapsulamento IP-in-IP entre pods de nós diferentes |
| **VXLAN** (problema #3.4) | UDP | 4789 | `192.168.128.0/17`, VPC | encapsulamento alternativo do Calico |

`192.168.128.0/17` e `192.168.255.0/24` são os ranges que a
[documentação oficial](https://techdocs.akamai.com/cloud-computing/docs/lke-network-firewall-details)
usa para clusters LKE standard (rede privada compartilhada da região); como
a doc não diferencia isso para clusters VPC-attached (Enterprise), as regras
liberam **os dois** — o range legado e a CIDR real da nossa VPC — como
superset seguro em vez de adivinhar qual vale.

---

## 3. Mecânica dos protocolos envolvidos

### 3.1 IKE (Internet Key Exchange) — as duas fases

O IKE não criptografa dados de aplicação — ele só **negocia** as chaves que
o ESP vai usar depois. Duas fases, em sequência:

- **Fase 1 (IKE_SA, "Main Mode" no IKEv1)**: os dois lados trocam mensagens
  (`ID`, `SA`, `KE`, `NONCE`, `HASH`) pra: (a) concordar num algoritmo
  (`proposals` no swanctl.conf), (b) fazer uma troca Diffie-Hellman
  (usando o grupo `modp1024`) que gera um segredo compartilhado sem nunca
  transmitir a chave em si pela rede, e (c) se autenticar mutuamente (aqui,
  via PSK — cada lado prova que conhece o mesmo segredo compartilhado sem
  revelá-lo diretamente, usando um HMAC sobre o material da negociação).
  Resultado: a **IKE_SA**, um canal autenticado e criptografado só pra
  negociar as próximas fases.
- **Fase 2 (CHILD_SA, "Quick Mode")**: dentro do canal já seguro da fase 1,
  os dois lados negociam os parâmetros do **ESP** de verdade — algoritmo
  (`esp_proposals`), quais sub-redes cada lado representa (`local_ts`/
  `remote_ts` — isso é o que garante que só `10.4.0.0/14 <-> 10.0.0.0/16`
  entra no túnel, não qualquer IP), e os SPIs (Security Parameter Index,
  identificadores das SAs de dados que vêm a seguir).

No log do `swanctl --initiate`, isso aparece literalmente:
```
[ENC] generating QUICK_MODE request 1281453887 [ HASH SA No KE ID ID ]
[NET] sending packet: from 172.233.21.44[4500] to 18.228.37.122[4500] (316 bytes)
[NET] received packet: from 18.228.37.122[4500] to 172.233.21.44[4500] (316 bytes)
[ENC] parsed QUICK_MODE response 1281453887 [ HASH SA No KE ID ID ]
[CFG] selected proposal: ESP:AES_CBC_128/HMAC_SHA1_96/MODP_1024/NO_EXT_SEQ
[IKE] CHILD_SA aws-tunnel1{2} established with SPIs ce1fe214_i c0e0bb6a_o and TS 10.4.0.0/14 === 10.0.0.0/16
```
`ce1fe214_i`/`c0e0bb6a_o` são os SPIs de entrada/saída — cada pacote ESP
carrega um desses no cabeçalho pra dizer "use a chave desta SA específica
pra decifrar".

### 3.2 ESP (Encapsulating Security Payload) — o que carrega os dados

Depois da fase 2, cada pacote IP original (ex: um SYN TCP de
`10.0.1.85` pra `10.4.0.2:30080`) é:
1. Todo o pacote IP original (cabeçalho + payload) é criptografado com
   AES-CBC-128.
2. Um cabeçalho ESP é colocado na frente: `SPI` (4 bytes, diz qual SA usar),
   `Sequence Number` (4 bytes, anti-replay), e depois o payload cifrado.
3. Um trailer ESP (padding + HMAC-SHA1 de autenticação) vai no final.
4. Isso tudo vira o **payload** de um novo pacote IP externo, cujo IP de
   origem/destino são os IPs públicos do túnel (`172.233.21.44` ↔
   `18.228.37.122`) — modo **tunnel** (não *transport*), que é o único modo
   que faz sentido aqui porque estamos roteando redes inteiras, não só
   protegendo uma conexão ponto-a-ponto entre os dois gateways.

Normalmente esse pacote externo usa o protocolo IP número **50** (ESP) 
diretamente, sem porta TCP/UDP nenhuma — é exatamente esse protocolo cru que
o firewall da Linode não sabe filtrar (problema #3.5).

### 3.3 NAT-T (NAT Traversal) — por que `encap = yes` resolve o problema do ESP

NAT-T existe originalmente pra resolver um problema diferente do nosso:
muitos NATs no meio do caminho não sabem lidar com o protocolo 50 (ESP) — só
entendem TCP/UDP, porque só esses têm porta pra fazer a tradução de
endereço. A solução do padrão IPsec (RFC 3947) é: se qualquer um dos lados
detecta um NAT no meio (ou é forçado via `forceencaps`/`encap=yes`), o ESP
inteiro passa a ser encapsulado dentro de um pacote **UDP**, na porta 4500 —
vira "ESP-in-UDP". O cabeçalho fica: `IP externo -> UDP porta 4500 -> [4
bytes de zero, o "Non-ESP Marker", só na fase de IKE] -> ESP -> payload
cifrado`.

Nós **não temos** NAT de verdade no caminho (IP público-a-IP público), mas
usamos o `encap = yes` mesmo assim **de propósito**, só pra fazer o ESP
"se disfarçar" de UDP comum — que é um protocolo que o firewall da Linode
sabe filtrar. É um uso do NAT-T fora do seu propósito original, mas
tecnicamente válido: o RFC não exige que exista NAT de verdade, só que os
dois lados concordem em usar o encapsulamento.

No `swanctl --list-sas`, a linha `TUNNEL-in-UDP` confirma que isso está
ativo:
```
aws-tunnel1: #2, reqid 1, INSTALLED, TUNNEL-in-UDP, ESP:AES_CBC-128/HMAC_SHA1_96/MODP_1024
```

### 3.4 IP-in-IP (protocolo 4, "IPENCAP") — por que o Calico precisa disso

Quando dois pods estão em **nós diferentes**, o pacote entre eles precisa
atravessar a rede física entre os nós — mas os IPs de pod (`10.6.x.x` neste
cluster) não são roteáveis nessa rede física (só os nós sabem chegar neles
via suas próprias interfaces de pod/veth). O Calico resolve isso
encapsulando: pega o pacote inteiro com IP de origem/destino de **pod**
(`10.6.0.30 -> 10.6.2.199`, por exemplo) e o embrulha dentro de outro pacote
IP cujo cabeçalho externo usa os IPs **dos nós** (`10.4.0.3 -> 10.4.0.2`),
com protocolo IP 4 (IPENCAP/IP-in-IP) no lugar de TCP/UDP/etc. O nó de
destino recebe, desencapsula, e entrega o pacote original pro pod local.
Sem esse protocolo liberado no firewall entre os nós, esse desencapsulamento
nunca chega — e tráfego que fica dentro do mesmo nó (onde não precisa
atravessar a rede física entre nós) nunca é afetado, o que explica o padrão
exato observado: funciona quando o pod de destino está no mesmo nó que
recebeu a requisição, falha (timeout total, sem resposta nenhuma) quando
está no outro.

### 3.5 VXLAN (UDP 4789) — o encapsulamento alternativo

VXLAN faz basicamente a mesma coisa que o IP-in-IP (encapsular tráfego de
pod entre nós), mas embrulhando dentro de um pacote **UDP** na porta 4789
em vez de usar o protocolo IP 4 diretamente — existe porque alguns ambientes
de rede lidam mal com protocolos IP "crus" que não são TCP/UDP/ICMP (o
mesmo tipo de limitação que vimos no próprio firewall da Linode com o ESP).
O Calico decide dinamicamente entre os dois modos dependendo da configuração
do cluster; como não temos acesso de administrador ao `FelixConfiguration`
desse cluster gerenciado pela Akamai pra saber qual modo está ativo, liberar
os dois protocolos foi mais rápido do que investigar isso via a API do
Kubernetes.

### 3.6 `net.ipv4.ip_forward` — o que essa flag realmente muda no kernel

Por padrão, um host Linux só entrega pacotes pra processos locais (se o IP
de destino bate com uma interface própria) ou descarta (se não bate e a
flag está desligada). Com `ip_forward=1`, o kernel passa a consultar a
**tabela de rotas** para qualquer pacote que chegue, mesmo que não seja
destinado a ele — e se achar uma rota, reenvia pela interface certa. É
exatamente esse comportamento que faz o gateway funcionar como **roteador**
entre a interface do túnel (onde o ESP chega e é decifrado pelo `xfrm`,
virando um pacote IP "normal" internamente) e a interface `eth1` (de onde
esse pacote precisa sair pra chegar em `10.4.0.2`). Sem isso, o kernel até
decifra o pacote (por isso o contador `in` da SA aumentava) mas descarta
depois de decifrado, porque não é dele e ele não está configurado pra
encaminhar nada.

### 3.7 MASQUERADE e por que a alternativa (rotas nos nós LKE) não é viável

`iptables -t nat -A POSTROUTING -s 10.0.0.0/16 -d 10.4.0.0/14 -j MASQUERADE`
reescreve o IP de **origem** de qualquer pacote que (a) já tenha passado
pela decisão de roteamento (por isso é na chain `POSTROUTING`, a última
antes de sair por uma interface) e (b) bata no filtro `-s 10.0.0.0/16 -d
10.4.0.0/14`, trocando o IP de origem real (`10.0.1.85`, o EC2 da AWS) pelo
IP da própria interface de saída do gateway (`10.4.0.10`). O kernel mantém
uma entrada na tabela de **conntrack** ligando "conexão original de
10.0.1.85" a "conexão traduzida de 10.4.0.10", e desfaz a tradução
automaticamente no caminho de volta.

Por que isso é necessário: sem o MASQUERADE, o nó LKE (`10.4.0.2`) veria o
pacote chegando com origem `10.0.1.85` — um IP que não está na mesma
sub-rede dele nem em nenhuma rota que ele conhece — e o pacote de resposta
(`SYN-ACK`) seria enviado de volta usando a rota **padrão** do nó (que não
passa pelo gateway VPN), se perdendo. Com o MASQUERADE, o nó vê a origem
como `10.4.0.10` — um endereço dentro da própria VPC dele, pro qual ele já
sabe responder diretamente (mesma sub-rede, sem rota especial nenhuma). Essa
é também a razão de nunca termos precisado adicionar rotas customizadas nos
nós do LKE (que nem seria possível — são gerenciados pela Akamai, não temos
acesso de provisionamento neles): do ponto de vista deles, o tráfego nunca
"veio de fora", sempre pareceu vir de outro membro comum da VPC.

---

## 4. Cronologia técnica completa: cada problema, comando exato, e causa raiz

### 4.1 NodePort exposto publicamente sem firewall

**Encontrado por**: revisão de arquitetura antes de aplicar, não em produção.
Nós do LKE recebem IP público por padrão na Linode (não existe opção de "nó
privado apenas"); um `Service` `NodePort` escuta em **todas** as interfaces
do nó, incluindo a pública.

**Correção**: `linode_firewall.lke_nodes`, anexado via `pool.firewall_id`
(campo direto do bloco `pool` do recurso `linode_lke_cluster` — evita
depender de anexar o firewall manualmente depois via API/CLI a cada nó
criado/recriado pelo autoscaler).

### 4.2 Firewall bloqueou o próprio Kubernetes

**Antecipado** consultando a
[doc oficial](https://techdocs.akamai.com/cloud-computing/docs/lke-network-firewall-details)
antes de aplicar — não foi um erro em produção, mas listado aqui porque a
regra completa só ficou correta depois dos problemas #4.3/#4.4.

### 4.3 NodePort intermitente (causa raiz: IPENCAP faltando)

**Comando que revelou o padrão**:
```bash
kubectl run debug-hostnet --image=curlimages/curl --restart=Never \
  --overrides='{"spec":{"hostNetwork":true}}' -- sleep 300
kubectl exec debug-hostnet -- curl -s --connect-timeout 5 \
  -o /dev/null -w "http_code=%{http_code}\n" http://10.4.0.2:30080/
```
Rodando o mesmo `curl` de dentro de um pod com `hostNetwork` (ou seja,
usando a stack de rede do próprio nó) contra o IP da VPC de **outro** nó
retornava `200` consistentemente — provando que o tráfego node-to-node
dentro do cluster já funcionava. O mesmo teste rodado de uma instância
**fora** do cluster (o gateway VPN) tinha ~0% de sucesso antes da correção.
A diferença entre os dois: tráfego same-node vs cross-node do Service (já
que o `debug-hostnet` só tem 1 réplica ativa como alvo por vez, e o teste
direto do gateway acerta ora o pod local ao nó testado, ora o pod remoto,
dependendo de qual `Endpoint` o `kube-proxy` escolhe).

**Confirmação via captura de pacote** (depois de identificar a hipótese):
```bash
tcpdump -i eth1 -n host 10.4.0.2 -c 10
```
mostrou o SYN saindo normalmente do gateway (`10.4.0.10.57250 >
10.4.0.2.30080: Flags [S]`), retransmitido a cada ~1s sem nenhum SYN-ACK de
volta — consistente com o pacote chegando no nó, o nó tentando encaminhar
pro pod (em outro nó, via IP-in-IP) e esse encapsulamento sendo descartado
pelo firewall antes de sair do nó de origem.

**Correção**: regra `protocol = "IPENCAP"` no `linode_firewall.lke_nodes`.
Resultado imediato: de falha quase total pra ~70% de sucesso.

### 4.4 Resíduo de ~30% de falha (causa: VXLAN)

Mesmo padrão de sintoma do #4.3, taxa menor. Adicionada regra `UDP/4789`.
Resultado: ~80-90% de sucesso em 10 tentativas seguidas
(`attempt-http_code=200` 8 de 10 vezes no teste final). O resíduo restante
não foi investigado a fundo porque não bloqueia o objetivo do teste (provar
que a conectividade via túnel funciona) — fica registrado como possível
próximo passo se a confiabilidade completa for exigida depois.

### 4.5 Linode Cloud Firewall rejeita protocolo ESP

**Comando e erro exato**:
```
Error: Failed to Update Firewall Rules 91011488
[400] [inbound[2].protocol] Invalid firewall rule protocol
```
com `protocol = "50"`. Tentativa seguinte com `protocol = "ESP"` (nome em
vez de número) falhou já na validação do **provider** Terraform, antes
de chegar na API:
```
Expected ALL, TCP, UDP, ICMP, IPENCAP, or a protocol number from 0 to 255
without leading zeros, got "ESP".
```
Essa segunda mensagem é reveladora: o *schema* do provider aceita qualquer
número 0-255 (não valida contra uma lista), mas a *API real* da Linode
rejeitou "50" mesmo assim com um 400 — ou seja, o provider permite formatar
o pedido, mas o backend da Linode só implementa de fato TCP/UDP/ICMP/ALL/
IPENCAP. `IPENCAP` (usado nos problemas #4.3) funciona porque está nessa
lista finita; ESP não está, apesar de ambos serem "só um número de protocolo
IP" do ponto de vista do padrão.

**Correção**: nenhuma regra de ESP no firewall — em vez disso, o ESP nunca
trafega "cru": `encap = yes` no `swanctl.conf` garante que ele sempre vai
encapsulado em UDP/4500 (seção 3.3), que já tem regra própria.

### 4.6 Bootstrap preso um dia inteiro num prompt de debconf

**Como foi descoberto**: `configure-tunnel.sh` falhou com
```
E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 1236 (apt-get)
```
Investigando via SSH:
```bash
ps aux | grep -E 'apt|dpkg|unattended'
```
revelou:
```
root   734  ... /usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal
root  1236  ... apt-get install -y strongswan strongswan-pki libcharon-extra-plugins iptables-persistent
root  1452  ... dpkg --status-fd 43 --configure --pending
root  1596  ... /usr/bin/perl /usr/share/debconf/frontend /var/lib/dpkg/info/iptables-persistent.postinst configure
root  1605  ... /bin/sh /var/lib/dpkg/info/iptables-persistent.config configure
```
O PID 1236 era o `apt-get install` **original**, disparado pelo cloud-init
na criação da instância — rodando havia mais de 24 horas (confirmado pelo
timestamp "Jul27" ainda aparecendo quando o comando foi investigado em
"Jul28"). O processo 1605/1596 é o script de pós-instalação
(`postinst`) do pacote `iptables-persistent`, que usa `debconf` pra
perguntar interativamente "Save current IPv4 rules?" — sem
`DEBIAN_FRONTEND=noninteractive`, o debconf tenta usar um frontend que
precisa de TTY, não encontra um (cloud-init não fornece terminal), e o
processo fica bloqueado **para sempre** esperando uma resposta.

Consequência: como isso trava no **meio** do script de bootstrap (a
instalação de pacotes é a primeira coisa que ele faz), **nenhuma linha
depois dela chegou a rodar** — nem o `sysctl` de IP forwarding (#4.7), nem
a regra de MASQUERADE (#4.8), nem o `systemctl enable`.

**Recuperação manual** (a instância já existia, não dava pra só recriar):
```bash
echo 'iptables-persistent iptables-persistent/autosave_v4 boolean true' | debconf-set-selections
echo 'iptables-persistent iptables-persistent/autosave_v6 boolean true' | debconf-set-selections
kill -9 1236 1452 1453 1454 1455 1596 1605
DEBIAN_FRONTEND=noninteractive apt-get install -y -f -o Dpkg::Options::='--force-confold'
```
(a primeira tentativa de `dpkg --configure -a` ainda bateu num SEGUNDO
prompt interativo — dessa vez sobre `/etc/ipsec.conf` ter sido modificado
por nós; resolvido com `-o Dpkg::Options::='--force-confold'`, que
instrui o dpkg a manter automaticamente qualquer arquivo de configuração já
modificado localmente em vez de perguntar.)

**Correção definitiva** (`linode/scripts/vpn-gateway-bootstrap.sh.tpl` e
`scripts/configure-tunnel.sh`): `export DEBIAN_FRONTEND=noninteractive` +
pré-resposta via `debconf-set-selections` **antes** de qualquer
`apt-get install`, e `-o Dpkg::Options::="--force-confold"` em qualquer
instalação subsequente que possa re-perguntar sobre arquivos já
modificados.

### 4.7 `ip_forward` desligado (consequência direta do #4.6)

**Sintoma**: IKE_SA e CHILD_SA `ESTABLISHED` dos dois lados (`swanctl
--list-sas` limpo, telemetria da AWS mostrando os dois túneis tentando
subir), mas nenhum pacote de teste chegava no cluster.

**Diagnóstico**:
```bash
sysctl net.ipv4.ip_forward
# net.ipv4.ip_forward = 0
```
**Correção**: `sysctl -w net.ipv4.ip_forward=1` (efeito imediato, em
memória) + confirmar a linha `net.ipv4.ip_forward=1` presente e
descomentada em `/etc/sysctl.conf` (efeito persistente entre reboots — sem
isso, um reboot do gateway voltaria a desligar o forwarding).

### 4.8 Regra de MASQUERADE ausente (consequência direta do #4.6)

**Diagnóstico decisivo**: em vez de ficar testando a aplicação repetidamente,
o sinal mais direto veio do próprio strongSwan:
```
aws-tunnel1: #2, reqid 1, INSTALLED, TUNNEL-in-UDP, ESP:AES_CBC-128/HMAC_SHA1_96/MODP_1024
    in  ce1fe214,   1260 bytes,    21 packets,   313s ago
    out c0e0bb6a,      0 bytes,     0 packets
```
`in` não-zero e `out` sempre zero, **por SA**, é a assinatura exata de
"pacotes estão chegando e sendo decifrados corretamente, mas nada volta" —
ou seja, o problema está depois da decifração (roteamento/NAT), não no
túnel IPsec em si. Confirmado com:
```bash
iptables -t nat -L POSTROUTING -v -n
# Chain POSTROUTING (policy ACCEPT 0 packets, 0 bytes)
#  pkts bytes target     prot opt in     out     source     destination
#  (vazio)
```
**Correção**: recriar a regra manualmente e persistir com
`netfilter-persistent save` (grava o ruleset atual em
`/etc/iptables/rules.v4`, que o serviço `netfilter-persistent` recarrega no
boot).

### 4.9 `strongswan-starter` sem os plugins `stroke`/`vici`

**Sintoma**: com a config ainda no formato clássico (`ipsec.conf` +
`ipsec.secrets`), `systemctl restart strongswan-starter` reportava
`active (running)`, mas:
```
connecting to 'unix:///var/run/charon.ctl' failed: No such file or directory
failed to connect to stroke socket 'unix:///var/run/charon.ctl'
```
Mesmo com `auto=start` no `ipsec.conf` (que deveria mandar o `starter`
iniciar a conexão sozinho, sem precisar de comando manual). Nenhuma SA
aparecia em lugar nenhum (`ip xfrm state` vazio) por mais que se tentasse.

**Diagnóstico**: `journalctl -u strongswan-starter` mostrou a lista completa
de plugins carregados pelo `charon` nessa primeira tentativa:
```
00[LIB] loaded plugins: charon aesni aes rc2 sha2 sha1 md5 mgf1 random nonce
x509 revocation constraints pubkey pkcs1 pkcs7 pkcs12 pgp dnskey sshkey pem
openssl pkcs8 fips-prf gmp agent xcbc hmac kdf gcm drbg attr kernel-netlink
resolve socket-default connmark forecast farp updown eap-identity [...]
```
Nem `stroke` nem `vici` aparecem nessa lista. Sem nenhum dos dois plugins de
controle carregados, não existe **nenhuma** interface pela qual `starter`
(ou qualquer outra ferramenta) consiga instruir o `charon` a fazer alguma
coisa — ele fica rodando, mas surdo a comandos.

**Correção**: instalar o pacote `strongswan-swanctl` (que traz consigo os
plugins que faltavam) e **reiniciar** `strongswan-starter` — depois disso, o
mesmo comando de log passou a mostrar `... connmark forecast farp stroke
vici updown ...`, com os dois presentes. A partir daqui, a ferramenta de
controle usada mudou de `ipsec` (interface stroke) para `swanctl`
(interface vici), e a configuração de `ipsec.conf`/`ipsec.secrets` para
`/etc/swanctl/swanctl.conf`.

### 4.10 `strongswan-starter.service` recusa iniciar sem `ipsec.conf`

**Sintoma**: ao apagar `/etc/ipsec.conf` (raciocínio: "não uso mais essa
interface, não preciso do arquivo"), o serviço passou a falhar:
```
Active: failed (Result: exit-code)
Process: ExecStart=/usr/sbin/ipsec start --nofork (code=exited, status=2)
ipsec[...]: no files found matching '/etc/ipsec.conf'
ipsec[...]: failed to open config file '/etc/ipsec.conf'
ipsec[...]: unable to start strongSwan -- fatal errors in config
```
**Causa**: o binário `ipsec start` (chamado pelo `ExecStart` da unit
systemd `strongswan-starter.service`) é hardcoded pra abrir
`/etc/ipsec.conf` como parte da sua inicialização, **independente** de
haver ou não conexões definidas nele, e independente de a configuração real
estar inteiramente em `swanctl.conf`. Sem o arquivo, o processo nem chega a
subir o `charon` — trata isso como erro fatal de configuração antes mesmo
de começar.

**Correção**: escrever um `ipsec.conf` mínimo válido (`config setup`, sem
nenhum bloco `conn`) em vez de remover o arquivo. Isso satisfaz o
`strongswan-starter` na inicialização; toda a configuração de conexão real
continua vindo exclusivamente do `swanctl.conf`, carregado depois via
`swanctl --load-all`.

### 4.11 Comando `aws` batendo na região errada

**Sintoma**:
```
An error occurred (InvalidVpnConnectionID.NotFound) when calling the
DescribeVpnConnections operation: The vpnConnection ID
'vpn-03fa95fa16d034601' does not exist
```
com o ID correto copiado direto do `terraform output`.

**Causa**: `aws configure list` mostrava `region us-east-1` como padrão da
CLI local, mas todos os recursos foram criados em `sa-east-1`
(`var.aws_region` no Terraform). A AWS API é regionalizada — um
`describe-vpn-connections` sem `--region` explícito procura só na região
default do perfil, que aqui estava errada.

**Correção**: output `aws_region` adicionado em `aws/outputs.tf`
(simplesmente ecoa `var.aws_region`), e todo comando `aws` do script e do
README passou a incluir `--region "$(terraform output -raw aws_region)"`
explicitamente — elimina a dependência do default local do CLI, que pode
divergir do estado real de qualquer projeto específico.

### 4.12 Conversão de algoritmos do formato AWS pro formato strongSwan

**XML real retornado por**
`aws ec2 describe-vpn-connections --query 'VpnConnections[0].CustomerGatewayConfiguration'`:
```xml
<ike>
  <authentication_protocol>sha1</authentication_protocol>
  <encryption_protocol>aes-128-cbc</encryption_protocol>
  <lifetime>28800</lifetime>
  <perfect_forward_secrecy>group2</perfect_forward_secrecy>
  <mode>main</mode>
  <pre_shared_key>...</pre_shared_key>
</ike>
<ipsec>
  <protocol>esp</protocol>
  <authentication_protocol>hmac-sha1-96</authentication_protocol>
  <encryption_protocol>aes-128-cbc</encryption_protocol>
  <lifetime>3600</lifetime>
  <perfect_forward_secrecy>group2</perfect_forward_secrecy>
  <mode>tunnel</mode>
</ipsec>
```
**Primeira tentativa** (concatenação direta dos valores do XML, sem
conversão): gerou a string `aes-128-cbc-sha1-modp2`. O charon rejeitou:
```
08[CFG] algorithm '128' not recognized
08[CFG] skipped invalid proposal string: aes-128-cbc-sha1-modp2
```
**Causa**: a sintaxe de proposta do strongSwan (`ENC-INTEG-DH`, ex:
`aes128-sha1-modp1024`) não é a mesma nomenclatura que a AWS usa no XML.
`aes-128-cbc` precisa virar `aes128` (o strongSwan já assume CBC como modo
padrão pra esse cifrador, não é um token separado); `hmac-sha1-96` precisa
virar só `sha1`; e `group2` (nome do grupo Diffie-Hellman conforme
RFC 2409) precisa virar `modp1024` (nome do mesmo grupo na sintaxe do
strongSwan — grupo 2 é especificamente o MODP de 1024 bits).

**Correção**: mapeamento explícito em Python (`scripts/configure-tunnel.sh`):
```python
ENC_MAP = {"aes-128-cbc": "aes128", "aes-256-cbc": "aes256"}
INTEG_MAP = {"sha1": "sha1", "hmac-sha1-96": "sha1", "sha2-256": "sha256"}
DH_MAP = {"group2": "modp1024", "group14": "modp2048", "group19": "ecp256", "group20": "ecp384"}
```
em vez de concatenar os valores brutos do XML.

---

## 5. Lições técnicas

- **`DEBIAN_FRONTEND=noninteractive` não é opcional em `user_data`** —
  qualquer pacote que use `debconf` com uma pergunta (mesmo pacotes comuns
  como `iptables-persistent`) trava indefinidamente sem TTY, e derruba
  **tudo** que viria depois no mesmo script, silenciosamente.
- **Documentação oficial de firewall pode estar incompleta para topologias
  não previstas pelos autores** (aqui, VPC-attached/Enterprise) — só
  apareceu testando tráfego cross-node de verdade, não lendo a doc.
- **Um provider Terraform validar o formato não significa que a API aceita
  o valor** — `protocol` numérico 0-255 é aceito pelo schema, mas só um
  subconjunto (TCP/UDP/ICMP/ALL/IPENCAP) é aceito pela API real da Linode.
- **strongSwan mudou sua interface de controle padrão** (de `stroke`/
  `ipsec.conf` para `vici`/`swanctl`) e distribuições recentes (Ubuntu
  24.04) não carregam nenhuma das duas por padrão — o pacote extra
  (`strongswan-swanctl`) e um restart são obrigatórios.
- **O contador `in`/`out` de cada Child SA (`swanctl --list-sas`) é o sinal
  de diagnóstico mais rápido** para separar "problema é o túnel IPsec" de
  "problema é depois do túnel" (roteamento, NAT, firewall no destino) — bem
  mais direto do que ficar testando a aplicação repetidamente sem saber em
  qual camada o pacote está se perdendo.
- **Padrões de falha "intermitente" geralmente não são aleatórios** — o
  caso do NodePort (~0% → ~70% → ~90%) tinha uma variável escondida (qual
  nó/pod respondia) em cada etapa; isolar essa variável (testando via
  `hostNetwork`, comparando same-node vs cross-node) foi o que revelou os
  dois protocolos de encapsulamento faltando, em vez de assumir "flutuação
  de rede" e seguir em frente.
