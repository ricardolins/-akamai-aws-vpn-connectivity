# Roteiro de demo: acesso privado AWS → Akamai/Linode via VPN

Este roteiro assume que a infraestrutura **já está no ar** (estado atual do
Terraform em `linode/` e `aws/` — nada precisa ser recriado). O objetivo da
demo é mostrar, ao vivo, uma instância EC2 na AWS acessando um serviço
Kubernetes dentro do cluster LKE na Akamai **sem esse serviço estar exposto
publicamente em nenhum momento** — só alcançável por dentro do túnel
IPsec.

Para a arquitetura completa e o histórico de problemas resolvidos na
construção disso, veja [README.md](../README.md), [ARCHITECTURE.md](ARCHITECTURE.md)
e [BUILD_LOG.md](BUILD_LOG.md).

## Valores desta implantação (referência rápida)

| Item | Valor |
|---|---|
| IP público do gateway VPN (Linode) | `172.233.21.44` |
| IP do gateway VPN dentro da VPC | `10.4.0.10` |
| VPC Linode | `10.4.0.0/14` |
| VPC AWS | `10.0.0.0/16` |
| Instância EC2 de teste (IP público) | `15.228.190.76` |
| Instância EC2 de teste (IP privado) | `10.0.1.85` |
| Região AWS | `sa-east-1` |
| Região Linode | `br-gru` |
| VPN Connection ID (AWS) | `vpn-03fa95fa16d034601` |
| Endpoint do cluster LKE | `https://lke636244.api.br-gru.enterprise.linodelke.net:6443` |
| Serviço alvo | `nginx`, `Service` tipo `NodePort`, porta `30080` |

---

## Passo 0 — Antes de começar (checagem de 2 minutos)

Confirme que o túnel está de pé, do lado AWS:

```bash
cd aws
aws ec2 describe-vpn-connections --region sa-east-1 \
  --vpn-connection-ids vpn-03fa95fa16d034601 \
  --query 'VpnConnections[0].VgwTelemetry'
```

Espera-se pelo menos um dos dois túneis `"Status": "UP"`. Só um já é
suficiente para a demo (o setup atual é single-tunnel, não o design
redundante de produção — deixe isso claro se alguém perguntar).

Se **nenhum** dos dois estiver `UP`, entre por SSH no gateway e cheque o
lado Linode antes de prosseguir:

```bash
ssh -i <sua-chave> root@172.233.21.44
swanctl --list-sas
```

Veja a seção "Se algo não funcionar" no fim deste documento.

---

## Passo 0.5 — Lado AWS em detalhe (Console ou CLI)

Antes de ir para o EC2, vale mostrar as peças do lado AWS que tornam essa
conectividade possível — no Console (VPC → Site-to-Site VPN Connections)
ou via CLI, como abaixo. Cada comando aqui é só leitura (`describe-*`), não
altera nada.

### A VPN Connection completa

```bash
aws ec2 describe-vpn-connections --region sa-east-1 \
  --vpn-connection-ids vpn-03fa95fa16d034601 \
  --query 'VpnConnections[0].{State:State,Type:Type,StaticRoutesOnly:Options.StaticRoutesOnly,Routes:Routes,Telemetry:VgwTelemetry[*].{OutsideIp:OutsideIpAddress,Status:Status,AcceptedRoutes:AcceptedRouteCount}}'
```

Saída real desta implantação:

```json
{
    "State": "available",
    "Type": "ipsec.1",
    "StaticRoutesOnly": true,
    "Routes": [
        { "DestinationCidrBlock": "10.4.0.0/14", "State": "available" }
    ],
    "Telemetry": [
        { "OutsideIp": "18.228.37.122", "Status": "UP",   "AcceptedRoutes": 1 },
        { "OutsideIp": "52.67.58.178",  "Status": "DOWN", "AcceptedRoutes": 1 }
    ]
}
```

Pontos para narrar:
- `Type: ipsec.1` — é uma VPN Connection Site-to-Site "normal" da AWS, o
  mesmo produto usado para conectar datacenters on-premises, não algo
  exótico.
- `StaticRoutesOnly: true` — este teste usa rota estática, não BGP; é por
  isso que existe a entrada em `Routes` (`10.4.0.0/14`) em vez de uma
  sessão BGP negociando isso dinamicamente. Vale mencionar que o design de
  produção (documentado em [ARCHITECTURE.md](ARCHITECTURE.md)) usaria BGP
  para convergência automática em caso de falha de um gateway.
- **Dois túneis, um `UP` e um `DOWN`**: a AWS sempre cria 2 túneis por VPN
  Connection para redundância (dois IPs públicos diferentes,
  `18.228.37.122` e `52.67.58.178`) — aqui só o Tunnel 1 foi configurado no
  gateway Linode (é um teste single-box, não a topologia redundante de 2
  gateways discutida em ARCHITECTURE.md), então o Tunnel 2 fica `DOWN` por
  design, não por falha. Vale deixar isso explícito para não parecer que
  algo está quebrado.

### O Customer Gateway (representa o lado Linode, do ponto de vista da AWS)

```bash
aws ec2 describe-customer-gateways --region sa-east-1 \
  --query 'CustomerGateways[*].{Id:CustomerGatewayId,IpAddress:IpAddress,BgpAsn:BgpAsn,State:State}' --output table
```
```
-------------------------------------------------------------------
|                    DescribeCustomerGateways                     |
+--------+-------------------------+-----------------+------------+
| BgpAsn |           Id            |    IpAddress    |   State    |
+--------+-------------------------+-----------------+------------+
|  65000 |  cgw-0b18e0a78b9b0fe7e  |  172.233.21.44  |  available |
+--------+-------------------------+-----------------+------------+
```
`IpAddress` é literalmente o IP público do gateway strongSwan na Linode —
esse recurso é só um "cartão de identificação" que diz para a AWS "o outro
lado do túnel vive neste IP". `BgpAsn` está preenchido (obrigatório pelo
recurso), mas não é usado de fato aqui já que a conexão é `StaticRoutesOnly`.

### O Virtual Private Gateway (o lado AWS do túnel)

```bash
aws ec2 describe-vpn-gateways --region sa-east-1 \
  --query 'VpnGateways[*].{Id:VpnGatewayId,State:State,VpcAttachments:VpcAttachments}'
```
```json
[
    {
        "Id": "vgw-0a44a2f5a1e31ae31",
        "State": "available",
        "VpcAttachments": [
            { "VpcId": "vpc-08db6e875298a5e6a", "State": "attached" }
        ]
    }
]
```
Esse é o recurso que "termina" o túnel do lado da AWS e o anexa à VPC —
equivalente conceitual ao gateway strongSwan do lado Linode, mas totalmente
gerenciado pela AWS (sem instância EC2 própria, sem SO para administrar).

### A rota propagada (por que o EC2 sabe chegar na Linode sem rota manual)

```bash
aws ec2 describe-route-tables --region sa-east-1 \
  --filters "Name=vpc-id,Values=vpc-08db6e875298a5e6a" \
  --query 'RouteTables[*].{Id:RouteTableId,Main:Associations[0].Main,Routes:Routes[*].{Dest:DestinationCidrBlock,Target:join(``,[GatewayId||``,NatGatewayId||``]),Origin:Origin,State:State}}'
```
Saída real — a tabela de rotas da subnet onde o EC2 vive:
```json
{
    "Id": "rtb-025df220233ef502f",
    "Main": false,
    "Routes": [
        { "Dest": "10.0.0.0/16", "Target": "local",                    "Origin": "CreateRouteTable",        "State": "active" },
        { "Dest": "0.0.0.0/0",   "Target": "igw-00ec8ca52581b10e9",    "Origin": "CreateRoute",             "State": "active" },
        { "Dest": "10.4.0.0/14", "Target": "vgw-0a44a2f5a1e31ae31",    "Origin": "EnableVgwRoutePropagation","State": "active" }
    ]
}
```
A linha que importa é a terceira: `Origin: EnableVgwRoutePropagation` —
essa rota para `10.4.0.0/14` (a VPC da Linode) **não foi digitada à mão**,
ela foi propagada automaticamente pelo Virtual Private Gateway assim que a
VPN Connection ficou `available` (recurso
`aws_vpn_gateway_route_propagation` no Terraform). É essa rota que faz o
tráfego do EC2 para `10.4.0.0/14` ser enviado ao VGW em vez de cair no
`0.0.0.0/0 → Internet Gateway` — vale mostrar isso lado a lado com o `ip
route` do próprio EC2 no Passo 2, para fechar o raciocínio de ponta a ponta.

### No Console (alternativa visual ao CLI)

Se preferir mostrar na tela em vez do terminal: VPC Console →
**Site-to-Site VPN Connections** → selecionar `vpn-03fa95fa16d034601` →
aba **Tunnel Details** mostra os dois túneis com o mesmo status
UP/DOWN acima; aba **Static Routes** mostra a rota `10.4.0.0/14`; e em
**Route Tables** → a tabela da subnet do EC2 → a rota propagada aparece
com o ícone de "propagated" em vez de "static".

---

## Passo 1 — Mostrar que o serviço NÃO é público

Esse é o ponto central da demo: nenhum IP público consegue chegar no
`nginx` do cluster. Rode isso da SUA própria máquina (fora da VPC AWS e
fora da VPC Linode):

```bash
curl --connect-timeout 5 http://172.233.21.44:30080/
```

Esperado: timeout / connection refused. O IP público do gateway não tem
rota nenhuma para o `Service` — a única forma de chegar nele é pela VPC
interna, através do túnel.

---

## Passo 2 — Entrar na instância EC2 (lado AWS)

```bash
ssh -i <sua-chave> ubuntu@15.228.190.76
```

Uma vez dentro do EC2, mostre a tabela de rotas — é aqui que fica claro que
o tráfego para a rede da Akamai é roteado através do Virtual Private
Gateway, não pela internet:

```bash
ip route
# ou, mais explícito:
curl -s http://169.254.169.254/latest/meta-data/network/interfaces/macs/ 2>/dev/null # opcional, mostra metadata da NIC
```

(A rota específica `10.4.0.0/14 via <VGW>` foi propagada automaticamente
pelo `aws_vpn_gateway_route_propagation` no Terraform — vale mencionar que
isso é automático, não uma rota estática digitada à mão.)

## Passo 2.5 — Login detalhado no gateway strongSwan (lado Linode)

Esse é o coração da demo: o gateway não é um serviço gerenciado, é uma
instância Linux comum que você mesmo administra. Vale mostrar isso
explicitamente.

```bash
ssh -i ~/.ssh/vllm_storage_test root@172.233.21.44
```

(a chave usada aqui é a mesma cadastrada em `ssh_authorized_keys` no
`linode/terraform.tfvars`.)

### O strongSwan tem interface gráfica?

**Não.** strongSwan é administrado inteiramente por linha de comando — o
daemon (`charon`) expõe um socket de controle (a interface **vici**), e a
única forma "oficial" de falar com ele é a CLI `swanctl`. Não existe painel
web nem GUI desktop nesta implantação, e isso é intencional: como é um
"self-managed VPN box" (a Akamai/Linode não oferece VPN gerenciada), tudo
que existe de visibilidade vem do próprio Linux. O Cloud Manager da Linode
mostra a instância e o firewall de forma gráfica, mas **não** mostra nada do
estado das sessões IPsec — isso só existe via `swanctl` na própria caixa.
(Existem projetos de terceiros com GUI para strongSwan — ex: plugins de
NetworkManager para uso como *cliente* VPN numa estação de trabalho — mas
não se aplicam a um gateway servidor como este.)

### Ver o estado do túnel (comando central da demo)

```bash
swanctl --list-sas
```

Saída real desta implantação agora:

```
aws-tunnel1: #4, ESTABLISHED, IKEv1, 926609d3d9dbca3e_i* aa81ba500d158192_r
  local  '172.233.21.44' @ 172.233.21.44[4500]
  remote '18.228.37.122' @ 18.228.37.122[4500]
  AES_CBC-128/HMAC_SHA1_96/PRF_HMAC_SHA1/MODP_1024
  established 4046s ago, rekeying in 22605s
  aws-tunnel1: #29, reqid 1, INSTALLED, TUNNEL-in-UDP, ESP:AES_CBC-128/HMAC_SHA1_96/MODP_1024
    installed 2286s ago, rekeying in 684s, expires in 1314s
    in  cd3b5da1,      0 bytes,     0 packets
    out ce11a35c,      0 bytes,     0 packets
    local  10.4.0.0/14
    remote 10.0.0.0/16
```

Vale narrar cada linha ao vivo:
- `ESTABLISHED, IKEv1` — a Fase 1 (negociação de chaves) está de pé.
- `AES_CBC-128/HMAC_SHA1_96/.../MODP_1024` — os algoritmos negociados
  (criptografia / integridade / grupo Diffie-Hellman), copiados
  automaticamente do que a AWS gerou para esta conexão específica.
- `TUNNEL-in-UDP` — confirma que o ESP está viajando encapsulado dentro de
  UDP/4500 (NAT-T), não como protocolo IP 50 cru — necessário porque o
  Cloud Firewall da Linode não filtra ESP diretamente (ver
  [BUILD_LOG.md](BUILD_LOG.md) seção 4.5).
- `local 10.4.0.0/14` / `remote 10.0.0.0/16` — os *traffic selectors*: só
  tráfego entre essas duas redes passa por este túnel.
- `in`/`out` com contadores **zerados** aqui é normal — foram lidos num
  momento sem tráfego ativo; rode de novo logo depois de um `curl` do EC2
  (Passo 3) para ver os contadores subindo ao vivo.

### Ver as rotas e o encaminhamento dentro da caixa

```bash
ip route
```
```
default via 172.233.21.1 dev eth0 proto static
10.4.0.0/14 dev eth1 proto kernel scope link src 10.4.0.10
172.233.21.0/24 dev eth0 proto kernel scope link src 172.233.21.44
```
Duas interfaces: `eth0` pública (172.233.21.44, por onde chega o ESP-in-UDP
vindo da AWS) e `eth1` na VPC (10.4.0.10, por onde o pacote decifrado sai
rumo ao nó do LKE). Nenhuma rota estática para a AWS aqui — quem decide "o
que entra no túnel" é a política IPsec (`ip xfrm policy`), não a tabela de
rotas.

```bash
ip xfrm policy
ip xfrm state
```
`xfrm policy` mostra as regras que dizem "pacotes de 10.4.0.0/14 para
10.0.0.0/16 (e vice-versa) devem ser tratados pelo IPsec"; `xfrm state`
mostra as **SAs** (Security Associations) instaladas de fato no kernel —
essa é a camada que realmente cifra/decifra, o `swanctl` é só quem
configura isso via vici.

### Ver a regra de NAT (MASQUERADE) com contadores reais

```bash
iptables -t nat -L POSTROUTING -v -n
```
Saída real:
```
Chain POSTROUTING (policy ACCEPT 154 packets, 11196 bytes)
 pkts bytes target     prot opt in     out     source               destination
   16   960 MASQUERADE  0    --  *      *       10.0.0.0/16          10.4.0.0/14
```
O contador `pkts`/`bytes` sobe a cada requisição feita do lado AWS — rodar
esse comando antes e depois de um `curl` do Passo 3 é uma forma simples e
visual de provar que o tráfego realmente passou por aqui.

### Status do serviço

```bash
systemctl status strongswan-starter --no-pager
```
Deve mostrar `active (running)`. Não existe uma unit `strongswan.service`
separada nesta distro (Ubuntu 24.04) — `swanctl`/vici conversam com o mesmo
processo `charon` que esse serviço já sobe.

---

## Passo 3 — Acessar o serviço pela rede privada

Ainda dentro do EC2:

```bash
curl http://10.4.0.2:30080/
```

(`10.4.0.2` é o IP de um dos nós do LKE dentro da VPC — pegue o IP atual
com `kubectl get nodes -o wide` se quiser confirmar antes, ver Passo 4.)

Resultado esperado: a página HTML servida pelo `nginx`, confirmando que a
requisição atravessou:

```
EC2 (10.0.1.85) → Virtual Private Gateway → túnel IPsec (ESP-in-UDP/4500)
  → gateway strongSwan (172.233.21.44 / 10.4.0.10) → MASQUERADE
  → nó LKE (10.4.0.2) → Service NodePort → pod nginx
```

Tudo isso sem nenhum pacote trafegando como HTTP público — é útil rodar um
`traceroute` ou simplesmente enfatizar verbalmente que o único jeito desse
`curl` funcionar é porque o pacote está indo pelo túnel (a rota estática diz
isso, mas visualmente o comando parece "só um curl normal").

Se quiser reforçar visualmente com uma segunda tentativa, repita o `curl`
3-5 vezes seguidas — há uma taxa residual de ~10-20% de falha intermitente
por características de rede do Calico no cluster (documentada em
[BUILD_LOG.md](BUILD_LOG.md), seção 4.4); rodar algumas vezes mostra que a
maioria passa, e é importante deixar isso setado como expectativa antes da
demo para não parecer um problema ao vivo.

---

## Passo 3.5 — Ver os pacotes atravessando o gateway, ao vivo

Esta é a parte mais visual da demo: capturar o tráfego nas duas interfaces
do gateway *simultaneamente*, enquanto o `curl` roda do lado AWS, para
mostrar o pacote entrando cifrado numa interface e saindo em texto claro na
outra — a prova concreta de que o gateway está de fato decifrando e
roteando, não é só um `curl` "mágico".

Abra **dois terminais SSH** para o gateway (`root@172.233.21.44`), lado a
lado.

**Terminal A** — captura na interface pública (`eth0`), mostrando o ESP
chegando encapsulado em UDP/4500:
```bash
tcpdump -i eth0 -n udp port 4500
```
Saída esperada por pacote (ilustrativa — o conteúdo é cifrado, então só o
cabeçalho é legível):
```
IP 18.228.37.122.4500 > 172.233.21.44.4500: UDP-encap: ESP(spi=0xcd3b5da1,seq=...), length 132
```
Note que o IP de origem/destino é sempre o par de IPs **públicos** do túnel
(`18.228.37.122` ↔ `172.233.21.44`) e a porta é sempre `4500` — o `tcpdump`
não consegue (nem deveria conseguir) mostrar o conteúdo real do `curl` aqui,
só o envelope ESP.

**Terminal B** — captura na interface da VPC (`eth1`), mostrando o mesmo
pacote já decifrado, como tráfego HTTP comum:
```bash
tcpdump -i eth1 -n host 10.4.0.2
```
Saída esperada:
```
IP 10.4.0.10.4XXXX > 10.4.0.2.30080: Flags [S], seq ...
IP 10.4.0.2.30080 > 10.4.0.10.4XXXX: Flags [S.], seq ...
IP 10.4.0.10.4XXXX > 10.4.0.2.30080: Flags [P.], length ... GET / HTTP/1.1...
```
Aqui já dá pra ver, literalmente, o `GET / HTTP/1.1` do `curl` em texto
claro (`-A` no `tcpdump` mostra o payload ASCII se quiser ir mais fundo:
`tcpdump -i eth1 -A -n host 10.4.0.2`) — e note que a origem aparece como
`10.4.0.10` (o próprio gateway), não `10.0.1.85` (o EC2 real): esse é o
efeito do MASQUERADE, visível pacote a pacote.

Com os dois terminais abertos, rode o `curl` do Passo 3 no EC2 e observe os
dois aparecerem quase simultaneamente — um pacote ESP em A, imediatamente
seguido do HTTP decifrado em B. É essa correlação temporal que fecha a
demonstração: mesmo pacote, duas formas de mostrá-lo, um do lado de fora do
túnel e outro de dentro.

---

## Passo 4 (opcional) — Mostrar o lado Kubernetes

Isso requer `kubectl` configurado na sua máquina local (não no EC2), e seu
IP atual liberado no ACL do control plane do LKE Enterprise.

```bash
cd linode
export KUBECONFIG=$(pwd)/../kubeconfig.yaml
kubectl get nodes -o wide
kubectl -n vpn-test get pods -o wide
kubectl -n vpn-test get svc vpn-target
```

Mostra os 2 nós do cluster, os 2 pods do `nginx` (possivelmente em nós
diferentes — é isso que dá a taxa residual de falha do Passo 3), e o
`Service` com `TYPE=NodePort` e `PORT(S)=80:30080/TCP` — sem
`EXTERNAL-IP`, reforçando visualmente que não existe exposição pública.

**Nota**: se `kubectl` travar com `TLS handshake timeout`, é porque o ACL
do control plane só libera IPs específicos (`admin_ssh_cidr`/
`admin_ssh_cidr_v6` no `linode/terraform.tfvars`) e seu IPv6 atual mudou
desde a última vez (endereços IPv6 residenciais rotacionam por padrão).
Corrija ANTES da demo, não durante:

```bash
curl -s -6 https://ifconfig.me   # seu IPv6 atual
# atualize admin_ssh_cidr_v6 em linode/terraform.tfvars com esse valor/128
cd linode
terraform apply -target=linode_lke_cluster.vpn_test
```

Use `-target` especificamente nesse comando — um `terraform apply` sem
escopo neste diretório recriaria a instância do gateway VPN (há uma
diferença pendente, não perigosa em si, entre o script de bootstrap
salvo em disco e o que foi usado na criação original da instância), o que
derrubaria a configuração do túnel montada manualmente e quebraria a demo.
`-target` limita a mudança só ao recurso do cluster (ACL), sem tocar na
instância do gateway.

---

## Passo 5 — Encerrar a demo

Nada precisa ser desligado só por causa da demo. Se for o fim dos testes
de vez (não vai ser reusado), destruir os dois lados:

```bash
cd aws && terraform destroy
cd ../linode && terraform destroy
```

Caso contrário, deixe como está — o custo mensal é conhecido e documentado
no [README.md](../README.md) (seção "Cost").

---

## Se algo não funcionar durante a demo

Veja a seção "Troubleshooting" do [README.md](../README.md) — cobre queda
do túnel, `kubectl` travando, e o comportamento intermitente do NodePort.
Resumo dos dois mais prováveis:

- **`curl` do Passo 3 dá timeout total (não intermitente, sempre falha)**:
  verifique `swanctl --list-sas` no gateway — se o contador `in` estiver
  subindo mas `out` sempre `0`, é problema de roteamento/NAT no gateway, não
  do túnel em si (ver [BUILD_LOG.md](BUILD_LOG.md) seção 4.8).
- **Túnel aparece `DOWN` na AWS**: SSH no gateway, `swanctl --list-sas`; se
  vazio, `swanctl --load-all && swanctl --initiate --child aws-tunnel1`.
