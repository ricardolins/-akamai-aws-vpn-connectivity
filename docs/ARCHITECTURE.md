# Além do primeiro teste: redundância, DNS e descoberta de backends

Este repo implementa a versão mínima (1 gateway, rota estática, 1 túnel) só
pra validar que a conectividade funciona. Este documento registra as decisões
já discutidas para quando isso precisar virar algo mais robusto.

## Redundância

O gateway `strongSwan` da Linode hoje é ponto único de falha — mesmo a AWS
dando 2 túneis por VPN Connection, os dois terminam no mesmo IP.

**Solução**: duas caixas de VPN independentes na mesma VPC, cada uma como seu
próprio `Customer Gateway` na AWS (cada uma com sua própria VPN Connection —
2 túneis cada, 4 no total). Usar **BGP** (não rota estática) entre as caixas
e a AWS: a AWS detecta sozinha quando um túnel cai e redireciona pro outro
caminho — não precisa construir failover na mão (ao contrário do HA de NFS
documentado no projeto irmão, que precisa de Corosync+Pacemaker+IP flutuante,
porque ali não existe um "roteador" arbitrando qual caminho usar). Aqui quem
arbitra é o roteamento da própria AWS.

Um **Transit Gateway** (em vez de Virtual Private Gateway simples) permite as
duas caixas ativas ao mesmo tempo (ECMP), não só uma ativa e uma standby.

As duas caixas ficam na mesma VPC/região — a Linode não tem conceito de AZ
dentro da região, então a redundância aqui é "duas VMs independentes", não
"dois datacenters".

## DNS

Um workload na AWS que queira acessar o endpoint por nome (não IP cru):

1. **Route 53 Private Hosted Zone** na AWS, associada à VPC — resolve
   automaticamente pra qualquer EC2/pod usando o resolver padrão da VPC, sem
   configuração extra no cliente.
2. O NodeBalancer da Linode **sempre tem IP público** (não dá pra fazer
   VPC-only) — confirmado via API, contradiz um post antigo de 2021 do fórum
   da Linode que dizia o oposto (isso era sobre outra limitação: hoje dá pra
   anexar Cloud Firewall num NodeBalancer, só não dá pra tirar o IP público
   dele). Então o alvo estável do DNS não pode ser um NodeBalancer — precisa
   ser um proxy self-managed (HAProxy/nginx) numa instância dentro da VPC.
3. Redundância desse proxy: **keepalived/VRRP** com IP flutuante entre as
   caixas de VPN (podem ser as mesmas instâncias do túnel, rodando HAProxy
   junto). Mais simples que o caso do NFS porque não tem dado pra replicar —
   só decidir qual caixa segura o IP agora.
4. Route 53 aponta só pra esse IP flutuante — nunca muda, independente de
   qual caixa/túnel está ativo no momento.
5. **Por que não usar health check nativo da Route 53** pra isso: os health
   checks da Route 53 partem da rede pública da AWS, não conseguem alcançar
   um endpoint que só existe dentro do túnel privado. O failover acontece
   inteiramente dentro da rede privada (BGP escolhe o caminho, keepalived
   escolhe a caixa) — o DNS nunca precisa saber que algo mudou.

## Descoberta dinâmica de backends (sem perder automação)

Colocar um HAProxy na frente parece implicar manter a lista de backends na
mão — mas vale separar duas coisas:

- **O que já é automático**: o `Service` do vLLM/app é `NodePort` — o
  `kube-proxy` já distribui tráfego só pros pods saudáveis, não importa em
  qual nó você bateu. Falha de pod não é problema do HAProxy.
- **O que sobra de verdade**: só "quais **nós** (não pods) estão de pé agora"
  — muda bem menos que pods (só em evento de scaling/substituição de nó).

Duas formas de automatizar essa parte, sem construir um ingress controller
inteiro:

1. **Resolução por DNS dentro do HAProxy** (`resolvers` nativo do HAProxy,
   reconsultando periodicamente): a fonte é um **CoreDNS pequeno com o
   plugin `kubernetes`**, que já expõe a lista de nós `Ready` via DNS sem
   código novo.
2. Um script pequeno + **Runtime API do HAProxy** (`kubectl get nodes` a
   cada 30s, empurra add/remove de backend via socket Unix, sem reload).

Recomendação: opção 1 — reaproveita o tema de DNS já usado pro Route 53, e
reage à lista de nós (que muda pouco), não à de pods (que o kube-proxy já
resolve de graça).

## Proteção alternativa: NodeBalancer público + camadas

Caso a VPN se mostre operacionalmente cara demais pro benefício, a
alternativa discutida foi expor via **NodeBalancer público** protegido em
camadas (já confirmado como viável — existe um cluster real na mesma conta,
`akai-inference-chicago`, usando exatamente esse padrão):

1. **Cloud Firewall anexado direto no NodeBalancer** — restringe por IP de
   origem (ex: só o Elastic IP do NAT Gateway da AWS, não o range inteiro).
2. **mTLS** — certificado de cliente, sobrevive mesmo se o IP mudar/for
   spoofado. O vLLM não faz isso nativamente, precisa de proxy (nginx/Envoy)
   na frente.
3. **API key** — `--api-key` do servidor OpenAI-compatible do vLLM.
4. **WAF/rate limiting** — Akamai App & API Protector, já que é literalmente
   o que a empresa vende.
5. **Observabilidade** — logar/alertar tentativa de conexão fora da allowlist.

Essa alternativa é mais simples de operar (sem túnel, sem BGP, sem
keepalived) mas expõe uma superfície pública real, ainda que protegida em
camadas — a VPN evita essa superfície existir, ao custo de mais peças pra
manter.
