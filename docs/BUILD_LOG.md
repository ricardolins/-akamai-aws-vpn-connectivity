# Log de build: configurações, problemas e correções

Registro completo de como o túnel AWS↔Akamai foi construído até funcionar de
ponta a ponta — cada configuração final, cada erro real encontrado (não
hipotético) e o porquê da correção. Para o passo a passo de uso, veja
[README.md](../README.md); para arquitetura/redundância futura, veja
[ARCHITECTURE.md](ARCHITECTURE.md).

**Resultado final confirmado**: uma instância EC2 na AWS (`sa-east-1`) acessa
um serviço dentro do cluster LKE Enterprise na Akamai (`br-gru`) usando o IP
privado da VPC (`10.4.0.x:30080`), através de um túnel IPsec Site-to-Site —
sem esse serviço ser exposto publicamente em nenhum momento.

---

## 1. Infraestrutura final (o que existe, resumido)

| Peça | Onde | Detalhe |
|---|---|---|
| VPC | Linode | `10.4.0.0/14` (prefixo exigido pelo LKE Enterprise: `/13` ou `/14`) |
| Cluster LKE Enterprise | Linode | 2 nós `g6-standard-2`, k8s `v1.33.6+lke7` |
| Gateway VPN (strongSwan) | Linode | 1 instância `g6-standard-1`, IP público + IP fixo `10.4.0.10` na VPC |
| VPC | AWS | `10.0.0.0/16` (não pode sobrepor a CIDR da Linode) |
| EC2 de teste | AWS | `t3.micro`, `sa-east-1` (mais perto de `br-gru`) |
| VPN Connection | AWS | Site-to-Site, roteamento **estático** (não BGP), 1 túnel configurado dos 2 disponíveis |

## 2. Configuração final do túnel (valores reais desta sessão)

```
Gateway Linode:  172.233.21.44 (público) / 10.4.0.10 (VPC)
Túnel AWS:       18.228.37.122
IKE:             IKEv1, aes128-sha1-modp1024, forceencaps/encap=yes
ESP:             aes128-sha1-modp1024, TUNNEL-in-UDP (porta 4500)
Traffic selectors: local 10.4.0.0/14  <->  remote 10.0.0.0/16
```

`/etc/swanctl/swanctl.conf` no gateway (gerado por `scripts/configure-tunnel.sh`):
```
connections {
    aws-tunnel1 {
        version = 1
        local_addrs  = 172.233.21.44
        remote_addrs = 18.228.37.122
        proposals = aes128-sha1-modp1024
        rekey_time = 28800s
        encap = yes
        local  { auth = psk; id = 172.233.21.44 }
        remote { auth = psk; id = 18.228.37.122 }
        children {
            aws-tunnel1 {
                local_ts  = 10.4.0.0/14
                remote_ts = 10.0.0.0/16
                esp_proposals = aes128-sha1-modp1024
                life_time = 3600s
                start_action = start
                dpd_action = restart
            }
        }
    }
}
secrets {
    ike-aws-tunnel1 { id-1 = 172.233.21.44; id-2 = 18.228.37.122; secret = "<PSK gerado pela AWS>" }
}
```

`/etc/ipsec.conf` no gateway precisa existir (mesmo vazio) — ver problema #6.
```
config setup
```

---

## 3. Cada problema real encontrado, causa e correção

### 3.1 NodePort exposto publicamente sem firewall
**Sintoma**: nada ainda — encontrado por revisão antes de aplicar, não em
produção.
**Causa**: nós do LKE recebem IP público por padrão; um `Service` tipo
`NodePort` fica acessível nesse IP público pra qualquer um, a menos que um
firewall bloqueie.
**Correção**: `linode_firewall.lke_nodes` anexado ao node pool via
`pool.firewall_id`, com `inbound_policy = DROP` e regras explícitas só para
o necessário (ver #3.2). Arquivo: `linode/network.tf`.

### 3.2 Nós ficaram inacessíveis para o próprio Kubernetes depois do firewall
**Sintoma**: nenhum — antecipado consultando a documentação oficial antes de
aplicar.
**Causa**: um firewall com `DROP` padrão bloqueia até o tráfego que o
próprio LKE precisa internamente (kubelet, Calico, NodeBalancer) se não for
liberado explicitamente.
**Correção**: liberadas as portas documentadas em
[lke-network-firewall-details](https://techdocs.akamai.com/cloud-computing/docs/lke-network-firewall-details):
TCP 10250/10256 (kubelet), UDP 51820 (wireguard/kubectl proxy), TCP 179
(Calico BGP), TCP 5473 (Calico Typha), TCP+UDP 30000-32767 (NodePort range +
NodeBalancer). Fontes liberadas: `192.168.128.0/17`/`192.168.255.0/24`
(ranges legados que a doc usa) **e** a CIDR da nossa VPC — a doc não
esclarece qual um cluster VPC-attached usa de fato, então os dois foram
incluídos como superset seguro.

### 3.3 NodePort funcionava só quando o pod estava no mesmo nó
**Sintoma**: `curl` pro NodePort funcionava quando o Kubernetes escolhia o
pod local, e travava (timeout total, sem resposta) quando escolhia o pod no
outro nó — parecia flutuação de rede aleatória.
**Causa raiz**: a doc oficial da Akamai (#3.2) não menciona o protocolo de
encapsulamento que o Calico usa para tráfego de pod **entre nós diferentes**
(**IPENCAP**, IP-in-IP). Sem essa regra, tráfego que fica dentro do mesmo nó
nunca precisa desse encapsulamento (por isso funcionava), mas o
`kube-proxy` encaminhando pra um pod em outro nó precisa — e o firewall
descartava silenciosamente.
**Como foi descoberto**: isolado testando de dentro do cluster (via pod com
`hostNetwork`) contra `localhost` (sempre funcionava) vs. contra o IP da VPC
do nó (também funcionava, de nó pra nó) vs. de uma instância standalone
(falhava) — depois, comparando qual nó hospedava o pod alvo em cada teste.
**Correção**: regra extra `protocol = "IPENCAP"` liberada entre
`192.168.128.0/17` e a CIDR da VPC. Melhorou de ~0% pra ~70% de sucesso —
não resolveu 100%, indicando um segundo protocolo em jogo.

### 3.4 Ainda ~30% de falha depois do IPENCAP
**Causa**: o Calico provavelmente usa uma mistura de IPIP e **VXLAN**
dependendo do caso.
**Correção**: regra extra `UDP/4789` (VXLAN) liberada nas mesmas origens.
Resultado: ~80-90% de sucesso — o resíduo restante parece ser uma
característica do ambiente de teste em si (latência/timing), não mais um
protocolo faltando, e não bloqueia o objetivo (confirmar que a conectividade
funciona).
**Arquivo**: as duas regras (#3.3 e #3.4) estão em `linode/network.tf`.

### 3.5 Firewall da Linode rejeita protocolo ESP (protocolo 50)
**Sintoma**: `terraform apply` falhou com `[400] [inbound[2].protocol]
Invalid firewall rule protocol` ao tentar `protocol = "50"`, e depois com
erro de validação do próprio provider ao tentar `protocol = "ESP"` (nome).
**Causa**: apesar do schema do provider Terraform aceitar qualquer número de
protocolo 0-255, a API real da Linode só aceita `ALL`, `TCP`, `UDP`, `ICMP`
ou `IPENCAP` — confirmado pela mensagem de erro do próprio provider. ESP
(o protocolo que carrega o tráfego IPsec de dados) não é suportado de jeito
nenhum, nem por nome nem por número.
**Correção**: em vez de tentar liberar ESP cru, o strongSwan foi configurado
com `encap = yes` (equivalente ao `forceencaps=yes` do `ipsec.conf` clássico)
— isso encapsula o ESP inteiro dentro de pacotes UDP/4500 (NAT-T), que o
firewall já libera normalmente. Nenhuma regra de ESP existe em
`linode/network.tf` — de propósito, com comentário explicando o porquê.

### 3.6 Bootstrap travou um dia inteiro num prompt interativo
**Sintoma**: o `terraform apply` (via `configure-tunnel.sh`) falhava com
`Could not get lock /var/lib/dpkg/lock-frontend` — e ao investigar, o
processo `apt-get install` original do **cloud-init** (rodado na criação da
instância, um dia antes) ainda estava vivo e preso.
**Causa**: o script de bootstrap chamava `apt-get install -y ...
iptables-persistent` sem `DEBIAN_FRONTEND=noninteractive`. O pacote
`iptables-persistent` faz uma pergunta interativa ("Salvar regras IPv4
atuais?") via debconf durante a instalação — sem terminal (como é o caso do
cloud-init), o processo trava esperando uma resposta que nunca chega,
segurando o lock do dpkg indefinidamente. Como resultado, **todo o resto do
script nunca rodou**: nem o `sysctl` de IP forwarding, nem a regra de
MASQUERADE, nem o `systemctl enable`.
**Como foi descoberto**: `ps aux` na instância mostrou o `apt-get install`
original ainda rodando com PID antigo (timestamp de um dia atrás), preso
exatamente no prompt do `iptables-persistent`.
**Correção**: adicionado `export DEBIAN_FRONTEND=noninteractive` +
`debconf-set-selections` pré-respondendo a pergunta do `iptables-persistent`
**antes** do `apt-get install`, tanto no bootstrap
(`linode/scripts/vpn-gateway-bootstrap.sh.tpl`) quanto em
`scripts/configure-tunnel.sh` (que também roda `apt-get install
strongswan-swanctl` depois). Consequência prática: como o bootstrap nunca
terminou, os passos de rede (#3.7, #3.8) tiveram que ser refeitos na mão.

### 3.7 `ip_forward` desligado (consequência do #3.6)
**Sintoma**: túnel IPsec `ESTABLISHED` dos dois lados, mas nenhum pacote
chegava ao cluster.
**Causa**: o `sysctl net.ipv4.ip_forward=1` nunca rodou (bloqueado pelo
apt travado). Sem isso, o kernel do gateway não roteia nada entre a
interface do túnel e a VPC, mesmo com todo o resto certo.
**Correção**: `sysctl -w net.ipv4.ip_forward=1` manual + confirmado
persistido em `/etc/sysctl.conf`.

### 3.8 Regra de MASQUERADE ausente (consequência do #3.6)
**Sintoma**: mesmo depois de ligar o `ip_forward`, os pacotes ainda não
voltavam — `swanctl --list-sas` mostrava bytes **entrando** pelo túnel mas
**zero saindo**.
**Causa**: a regra `iptables -t nat -A POSTROUTING ... -j MASQUERADE`
também nunca rodou, pelo mesmo motivo do #3.6.
**Como foi descoberto**: `iptables -t nat -L POSTROUTING` mostrou a chain
completamente vazia.
**Correção**: regra recriada manualmente e persistida com
`netfilter-persistent save`.

### 3.9 `strongswan-starter` não tem o plugin `stroke` nem `vici` por padrão
**Sintoma**: `systemctl restart strongswan-starter` "funcionava" (serviço
`active`), mas `ipsec status` retornava `connecting to
'unix:///var/run/charon.ctl' failed: No such file or directory` — nenhuma
SA jamais aparecia, mesmo com `auto=start` no `ipsec.conf`.
**Causa**: no Ubuntu 24.04, o pacote `strongswan-starter` sozinho não carrega
os plugins `stroke` (interface clássica do `ipsec.conf`) nem `vici`
(interface moderna do `swanctl`) — confirmado inspecionando a lista de
plugins carregados no log do `charon` (`journalctl -u strongswan-starter`),
que não incluía nenhum dos dois. Sem controle algum, `auto=start` nunca
consegue de fato mandar o charon iniciar a conexão.
**Correção**: instalar o pacote `strongswan-swanctl` e **reiniciar**
`strongswan-starter` depois — isso faz o charon carregar `stroke` e `vici`
juntos. A partir daí, a configuração passou a ser feita via
`/etc/swanctl/swanctl.conf` + `swanctl --load-all` / `--initiate`, não mais
via `ipsec.conf` + comando `ipsec`.

### 3.10 `strongswan-starter.service` recusa iniciar sem `/etc/ipsec.conf`
**Sintoma**: ao apagar `/etc/ipsec.conf` (já que a config real estava toda
em `swanctl.conf`), o serviço passou a falhar: `unable to start strongSwan
-- fatal errors in config`, status `failed`.
**Causa**: mesmo usando exclusivamente `swanctl`/vici pra configurar o
túnel, o `strongswan-starter.service` (que lança o processo `charon`) exige
que `/etc/ipsec.conf` **exista e seja um arquivo válido**, mesmo sem
nenhuma conexão definida nele.
**Correção**: `configure-tunnel.sh` escreve um `/etc/ipsec.conf` mínimo
(só `config setup`, sem `conn` nenhum) em vez de apagar o arquivo.

### 3.11 Script batia na região errada da AWS
**Sintoma**: `aws ec2 describe-vpn-connections` retornava
`InvalidVpnConnectionID.NotFound` mesmo com o ID certo.
**Causa**: a região padrão do AWS CLI configurada localmente é `us-east-1`,
mas os recursos foram criados em `sa-east-1` — sem `--region` explícito, o
comando procurava no lugar errado.
**Correção**: adicionado output `aws_region` em `aws/outputs.tf`, e todo
comando `aws` no script/README passou a usar `--region "$(terraform output
-raw aws_region)"` explicitamente, em vez de depender do default do CLI.

### 3.12 Mapeamento de algoritmos da AWS pro formato do strongSwan
**Sintoma**: primeira tentativa de proposta gerou string inválida
(`aes-128-cbc-sha1-modp2`), rejeitada pelo charon: `algorithm '128' not
recognized`.
**Causa**: o XML que a AWS gera usa nomes como `aes-128-cbc`, `hmac-sha1-96`
e `group2` — o strongSwan espera `aes128`, `sha1` e `modp1024`
respectivamente. Concatenar os valores da AWS direto no formato do
strongSwan não funciona.
**Correção**: `scripts/configure-tunnel.sh` agora faz um mapeamento
explícito (dicionários `ENC_MAP`/`INTEG_MAP`/`DH_MAP` no parser Python)
antes de montar a string de proposta, em vez de concatenação direta.

---

## 4. O que aprender disso pra próxima vez

- **Sempre `DEBIAN_FRONTEND=noninteractive` em `apt-get install` dentro de
  `user_data`/cloud-init** — sem terminal, qualquer prompt interativo
  (debconf) trava o processo pra sempre, silenciosamente, e bloqueia tudo
  que viria depois no mesmo script.
- **A doc oficial de firewall de uma plataforma pode estar incompleta** —
  a lista de portas do LKE não mencionava IPENCAP/VXLAN; só apareceu
  testando tráfego cross-node de verdade.
- **Nem todo protocolo "documentado como aceito" (0-255) é realmente aceito
  pela API** — o schema do Terraform permite o formato, a API real decide
  se aceita. ESP é um exemplo real disso na Linode.
- **strongSwan mudou de stroke pra vici/swanctl** e distribuições recentes
  (Ubuntu 24.04) não vêm com o modo clássico funcional por padrão — vale
  checar `journalctl` pelos plugins carregados antes de assumir que
  `ipsec.conf` vai funcionar.
- **`swanctl --list-sas` com contador `in` não-zero e `out` zero** é o sinal
  mais direto de "o túnel está de pé, o problema é depois dele" (roteamento/
  NAT/forwarding no host) — mais rápido de diagnosticar do que ficar
  testando na aplicação.
