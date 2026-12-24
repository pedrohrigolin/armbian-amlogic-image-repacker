# Armbian Amlogic Image Repacker

[![Version](https://img.shields.io/badge/Version-v2.0.0-purple.svg)](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/releases/latest)
[![License: GPL-2.0-or-later](https://img.shields.io/badge/License-GPL--2.0--or--later-blue.svg)](LICENSE)
[![Shell Script](https://img.shields.io/badge/Shell_Script-Bash-green.svg)](https://www.gnu.org/software/bash/)
[![Armbian](https://img.shields.io/badge/Armbian-Focused-orange.svg)](https://www.armbian.com/)
[![Amlogic](https://img.shields.io/badge/Amlogic-Focused-blue.svg)](https://en.wikipedia.org/wiki/Amlogic)

> **Language / Idioma:** [English](README.en.md) | **[🟢 Português]**

Ferramenta interativa em Bash (`dialog`) para reempacotar imagens do **Armbian** em um layout **MBR de partição dupla** — **`BOOT` em FAT32** + **`ROOTFS` em `ext4`** — exigido para inicialização na grande maioria dos dispositivos com **SoCs Amlogic** (especialmente TV Boxes com U-Boot de fábrica). Aceita imagens Armbian de **1 ou 2 partições** (com `BOOT` em `ext2`, `ext4` ou `vfat` e `ROOTFS` em `ext4`, `f2fs`, `xfs` ou `nilfs2`), preserva a área de boot original anterior à primeira partição e valida os sistemas de arquivos gerados antes de entregar a imagem final.

**Autores:** [Pedro Rigolin](https://github.com/pedrohrigolin) e [Fábio Haruo](https://github.com/Haruo09)

> [!NOTE]
> **Quer apenas converter sua imagem agora?** Vá direto para [Como Usar (Guia Rápido)](#-como-usar-guia-rápido) e confira a tabela de [Entradas Aceitas e Recusadas](#-entradas-aceitas-e-recusadas-escopo). As seções seguintes detalham todas as alterações feitas na imagem, cálculos de espaço e garantias internas de integridade.

- **Por que existe:** as imagens oficiais do Armbian normalmente vêm em uma única partição `ext4` (ou com `/boot` separado em `ext2`/`ext4`, ou `ROOTFS` em `f2fs`/`xfs`/`nilfs2`), mas o U-Boot gravado de fábrica na maioria das TV Boxes Amlogic procura os scripts de inicialização (`aml_autoscript`, `s905_autoscript`, `boot.scr`) normalmente em uma **primeira partição FAT32 (`BOOT`)** dentro de uma tabela **MBR (`dos`)**.
- **O que entra:** arquivo `.img` descomprimido do Armbian com tabela **MBR** (`512` bytes/setor), contendo **1 partição** (`ROOTFS` com `/boot` interno) ou **2 partições** (`BOOT` + `ROOTFS`), sem jamais modificar o arquivo original (sempre anexado e montado em modo somente leitura).
- **O que sai:** uma nova imagem `.img` em `repacked-images/` com tabela **MBR**, área de boot pré-partição preservada e verificada byte a byte (`cmp`), **`p1` em FAT32** (`256 MiB` ou `512 MiB`) e **`p2` em `ext4`**, com `armbianEnv.txt` e `/etc/fstab` atualizados, verificada com `fsck.vfat` + `e2fsck` e acompanhada do hash **SHA-256** ao final.

```mermaid
flowchart LR
    A["Imagem Armbian (.img)<br/>1 ou 2 partições MBR"] -->|"Análise read-only<br/>+ cálculo de espaço"| B["armbian-amlogic-image-repacker.sh"]
    B -->|"Particionamento fdisk + cópia boot area<br/>+ rsync + fsck + SHA-256"| C["Nova imagem MBR (.img)<br/>p1: FAT32 (BOOT) + p2: ext4 (ROOTFS)"]
```

> [!WARNING]
> **Incompatibilidade com o instalador oficial do Armbian (`armbian-install` / `nand-sata-install`):** o instalador padrão embutido no Armbian assume layout de partição única `ext4` e não suporta o formato de partição dupla gerado por este repacker. Para instalar uma imagem reempacotada na memória interna (**eMMC**) ou em outro disco de dispositivos Amlogic, utilize o instalador dedicado: **[pedrohrigolin/armbian-install-amlogic](https://github.com/pedrohrigolin/armbian-install-amlogic)**.

---

## 📑 Sumário

- [🚀 Como Usar (Guia Rápido)](#-como-usar-guia-rápido)
  - [Requisitos](#requisitos)
  - [Estrutura de diretórios](#estrutura-de-diretórios)
  - [Passo a passo](#passo-a-passo)
  - [Telas interativas da execução](#telas-interativas-da-execução)
  - [Próximos passos após reempacotar](#próximos-passos-após-reempacotar)
- [📋 Entradas Aceitas e Recusadas (Escopo)](#-entradas-aceitas-e-recusadas-escopo)
  - [Layouts e sistemas de arquivos aceitos](#layouts-e-sistemas-de-arquivos-aceitos)
  - [Formatos e cenários recusados](#formatos-e-cenários-recusados)
- [🔄 O que o Script Altera (e o que Preserva) na Imagem](#-o-que-o-script-altera-e-o-que-preserva-na-imagem)
  - [O que é alterado na nova imagem](#o-que-é-alterado-na-nova-imagem)
  - [O que é preservado da imagem original](#o-que-é-preservado-da-imagem-original)
- [🔧 Detalhes Técnicos e Garantias de Segurança](#-detalhes-técnicos-e-garantias-de-segurança)
  - [Layout MBR gerado](#layout-mbr-gerado)
  - [Medição de espaço e redimensionamento automático](#medição-de-espaço-e-redimensionamento-automático)
  - [Travas de segurança e integridade](#travas-de-segurança-e-integridade)
- [💻 Compatibilidade, Limitações e Ambientes Testados](#-compatibilidade-limitações-e-ambientes-testados)
- [🩺 Logs, Solução de Problemas e Como Abrir uma Issue](#-logs-solução-de-problemas-e-como-abrir-uma-issue)
  - [Logs de sessão](#logs-de-sessão)
  - [Problemas comuns](#problemas-comuns)
  - [Como abrir uma Issue](#como-abrir-uma-issue)
- [👥 Autores e Contribuições](#-autores-e-contribuições)
- [🙏 Agradecimentos](#-agradecimentos)
- [📄 Licença e Aviso Legal](#-licença-e-aviso-legal)

---

## 🚀 Como Usar (Guia Rápido)

### Requisitos

1. **Privilégios de `root`:** obrigatório para anexar *loop devices* (`losetup`) e montar partições. Execute sempre com `sudo` (ou em sessão iniciada com `su -`, garantindo `/sbin` e `/usr/sbin` no `PATH`).
2. **Pacotes necessários (Debian / Ubuntu):** o script valida todos os binários antes de iniciar qualquer operação.

   ```bash
   sudo apt install ncurses-bin dialog dosfstools e2fsprogs util-linux fdisk diffutils rsync udev
   ```

   *(Binários verificados na partida: `awk`, `blkid`, `clear`, `cmp`, `dialog`, `dmesg`, `dumpe2fs`, `e2fsck`, `fdisk`, `findmnt`, `flock`, `fsck.vfat`, `losetup`, `mkfs.ext4`, `mkfs.vfat`, `mount`, `rsync`, `sha256sum`, `tput`, `truncate`, `udevadm` e `umount`.)*

3. **Espaço livre em disco no PC:** pelo menos o tamanho final da imagem que será gerada em `repacked-images/` (o script calcula o espaço livre real antes de criar o arquivo e recusa diretórios FAT32 quando a imagem final tiver `4 GiB` ou mais).
4. **Leitura de `f2fs`, `xfs` ou `nilfs2` (opcional):** não é necessário instalar `f2fs-tools`, `xfsprogs` nem `nilfs-tools` para reempacotar — basta que o **kernel Linux do PC** suporte montar o sistema de arquivos da imagem original em modo somente leitura (`mount -o ro`).

### Estrutura de diretórios

Todos os caminhos são resolvidos a partir da pasta do próprio script, independentemente do diretório atual de onde o comando for chamado:

```text
armbian-amlogic-image-repacker/
├── armbian-amlogic-image-repacker.sh
├── original-images/          ← Coloque aqui suas imagens Armbian (.img) descomprimidas
├── repacked-images/          ← As imagens reempacotadas são geradas aqui
└── logs/                     ← Logs detalhados de cada sessão (mantém os 10 mais recentes)
```

*(Se `original-images/`, `repacked-images/` ou `logs/` não existirem, o script os cria automaticamente.)*

### Passo a passo

```bash
# 1. Clone o repositório
git clone https://github.com/pedrohrigolin/armbian-amlogic-image-repacker.git
cd armbian-amlogic-image-repacker

# 2. Descompacte sua imagem Armbian (caso esteja em .img.xz ou .img.gz) e copie o .img para original-images/
xz -dk /caminho/para/Armbian_*.img.xz
cp /caminho/para/Armbian_*.img original-images/

# 3. Execute o repacker como root
sudo ./armbian-amlogic-image-repacker.sh
```

### Telas interativas da execução

1. **Seleção da imagem (`Image Selection`):** lista todos os arquivos `.img` em `original-images/` em ordem alfabética com seus respectivos tamanhos em unidades binárias (`GiB`/`MiB`).
2. **Análise somente leitura da origem:** valida tabela MBR, partições, sistemas de arquivos, links simbólicos de `/boot`, presença de `armbianEnv.txt` e `/etc/fstab` e mede os dados reais com `rsync --dry-run`. *(Se a imagem estiver montada ou anexada a algum loop device no PC, o script oferece desmontá-la e liberá-la com segurança antes de prosseguir.)*
3. **Tamanho da partição `BOOT` (`Boot Partition Size`):** exibe o volume exato ocupado pelos arquivos de `/boot` da imagem e permite escolher entre **`512 MiB`** (recomendado, maior folga para múltiplos kernels/initrds) ou **`256 MiB`**. Se `256 MiB` não comportar o `/boot` atual, o script oferece mudar automaticamente para `512 MiB`.
4. **Rótulos das partições (`Partition Labels`):** pré-preenchidos com `BOOT` (até `11` caracteres) e `ROOTFS` (até `16` caracteres), aceitando letras ASCII, dígitos, `_` e `-` (com botão `Reset` para restaurar os padrões).
5. **Ajuste de tamanho e conflito de nome (apenas se necessário):**
   - Se o `ROOTFS` (dados + folga de blocos + `256 MiB` livres) não couber no tamanho original após reservar a partição `BOOT`, o script mostra o tamanho original e o novo tamanho calculado e pergunta se deseja expandir a imagem (`Increase` / `Exit`);
   - Se `repacked_<nome>.img` já existir em `repacked-images/`, permite substituir (`Replace`), escolher outro nome com sugestão automática incremental `_2`, `_3`... (`Rename`) ou sair (`Exit`).
6. **Revisão final (`Confirm`):** resume imagem de origem, layout detectado (incluindo indicação de conversão como `f2fs -> ext4`), nome e tamanho da nova imagem, tamanhos/rótulos das duas partições e eventuais *features* `ext4` omitidas por limitação do PC host. **Nenhum arquivo é criado ou sobrescrito antes de confirmar `Start` nesta tela.**
7. **Conclusão e `SHA-256`:** após particionar, copiar, atualizar UUIDs, desmontar com `sync` e validar os dois sistemas de arquivos (`fsck.vfat -n` e `e2fsck -fn`), o script exibe a confirmação final e imprime no terminal limpo o caminho da imagem gerada e seu hash **`SHA-256`** pronto para cópia.

### Próximos passos após reempacotar

- **Scripts de boot para SoCs Amlogic (`autoscripts` e ajuste de DTB):** o repacker reorganiza as partições e prepara `armbianEnv.txt` e `/etc/fstab`, mas **não injeta** scripts específicos de *multiboot* para TV Boxes. Se a imagem original ainda não trouxer `aml_autoscript`, `s905_autoscript` e `boot.scr` compatíveis na partição `BOOT` (ou se você precisar configurar o `fdtfile=` do DTB da sua placa), consulte **[pedrohrigolin/amlogic-bootscripts-Armbian](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian)**.
- **Instalação na memória interna (`eMMC`) ou em outro disco:** para transferir o sistema iniciado pelo pendrive/cartão SD para a eMMC do aparelho, utilize o **[pedrohrigolin/armbian-install-amlogic](https://github.com/pedrohrigolin/armbian-install-amlogic)** (que inclui injetores para preparar diretamente o arquivo `.img` reempacotado ou o pendrive já gravado).

---

## 📋 Entradas Aceitas e Recusadas (Escopo)

O produto final é **sempre o mesmo**: tabela **MBR (`dos`)**, setores de `512` bytes, **`p1` em FAT32** e **`p2` em `ext4`**. As tabelas abaixo resumem tudo o que o repacker aceita ou barra na entrada.

### Layouts e sistemas de arquivos aceitos

| Layout da imagem original | Partição 1 (`p1`) | Partição 2 (`p2`) | Casos de uso típicos no Armbian |
| :--- | :--- | :--- | :--- |
| **1 partição MBR** (`512` B/setor) | **`ROOTFS`** em `ext4`, `f2fs`, `xfs` ou `nilfs2` *(com `/boot` dentro de `p1`)* | — | Imagens oficiais padrão do Armbian (`BOOTFS_TYPE=none`, `ROOTFS_TYPE=ext4`) ou builds customizados de partição única. |
| **2 partições MBR** (`512` B/setor) | **`BOOT`** em `ext2`, `ext4` ou `vfat` *(contendo `armbianEnv.txt`, sem pasta `/EFI`)* | **`ROOTFS`** em `ext4`, `f2fs`, `xfs` ou `nilfs2` *(contendo `/etc/fstab`)* | Builds do Armbian com `/boot` dedicado (`ext2`/`ext4`/`fat`), imagens com `ROOTFS` alternativo (`f2fs`/`xfs`/`nilfs2`) ou **reempacotamento de uma imagem já convertida** (ex.: alterar `BOOT` de `256 MiB` para `512 MiB` ou trocar rótulos). |

### Formatos e cenários recusados

| Entrada / Condição | Comportamento | Motivo técnico |
| :--- | :--- | :--- |
| **Tabela GPT** ou imagem sem tabela de partições | **Recusada** | O escopo é estritamente MBR (`dos`). Em imagens GPT, os setores `1..33` guardam o cabeçalho GPT, incompatível com a cópia da área de boot MBR. |
| **Imagens UEFI / EFI System Partition** (`p1` FAT com diretório `/EFI`) | **Recusada** | Imagens UEFI mantêm o `/boot` real dentro do `ROOTFS` e usam GRUB/EFI em vez do fluxo U-Boot + `armbianEnv.txt`. |
| **`0` ou `3+` partições**, setores `!= 512` B ou tamanho `> 2 TiB` | **Recusada** | Fora do contrato estrutural de imagens Armbian MBR (`32-bit` LBA com setores de `512` bytes). |
| **`btrfs`** (`ROOTFS`) | **Recusada** | O uso de subvolumes (`@`, `@home`, `@var`, snapshots), opções `subvol=` e replay de *log tree* impede uma conversão genérica segura sem risco de diretórios vazios. |
| **LUKS (`crypto_LUKS`)**, **LVM (`LVM2_member`)** ou **NFS** | **Recusada** | Exigem desbloqueio criptográfico, reconstrução de `initramfs`/`crypttab`, ativação de Volume Groups no host ou não possuem `ROOTFS` local. |
| **Arquivos comprimidos** (`.img.xz`, `.img.gz`, `.zip`) | **Não listados** | O menu lista apenas arquivos `.img` descomprimidos em `original-images/`. Descompacte antes com `xz -d` ou `gunzip`. |
| **Ausência de `armbianEnv.txt` ou `/etc/fstab`** *(ou partições invertidas)* | **Recusada** | O repacker valida os dois arquivos antes de perguntar qualquer opção (e avisa especificamente caso `armbianEnv.txt` esteja na `p2` de uma imagem de 2 partições). |
| **Journal ou log sujo** (`needs_recovery` em `ext2`/`ext4`, ou log pendente em `xfs`) | **Recusada** | Como a imagem original jamais é aberta para escrita (`losetup -r`), o kernel não pode reproduzir journals pendentes. Repare uma **cópia** da imagem antes. |
| **Links simbólicos absolutos ou quebrados em `/boot`** | **Recusada** | FAT32 não suporta symlinks (`rsync -L` copia o alvo). Um link absoluto apontaria para arquivos do PC host e um link quebrado não tem alvo válido. |
| **Conteúdo de `/boot` acima de `95%` de `512 MiB`** (~`486,4 MiB`) | **Recusada** | `512 MiB` é o teto da partição `BOOT`; remova kernels/initrds antigos da imagem original caso ultrapasse esse limite. |

---

## 🔄 O que o Script Altera (e o que Preserva) na Imagem

Para que não haja nenhuma surpresa ao inicializar ou inspecionar a imagem resultante, abaixo está a lista completa do que muda e do que permanece idêntico.

### O que é alterado na nova imagem

1. **Tabela de partições e novos UUIDs:**
   - Uma nova tabela MBR (`dos`) de 2 partições é criada com `fdisk` e formatada do zero (`mkfs.vfat -F 32` e `mkfs.ext4`), gerando **novos UUIDs** para `BOOT` e `ROOTFS`.
2. **`/armbianEnv.txt` (na partição `BOOT`):**
   - Todas as linhas `rootdev` e `rootfstype` existentes (inclusive comentadas com `#`) são removidas, e ao final do arquivo são gravadas:
     ```ini
     rootdev=UUID=<novo-uuid-rootfs>
     rootfstype=ext4
     ```
   - **Quando o `ROOTFS` original NÃO é `ext4` (`f2fs`, `xfs` ou `nilfs2`):** se o `armbianEnv.txt` contiver opções `rootflags=...` ou `rootfstype=...` dentro de `extraargs=` ou `extraboardargs=`, ou uma linha `rootflags=...` isolada, o script **exibe um aviso durante a análise** e **remove apenas essas opções da nova imagem** (mantendo todos os demais parâmetros do kernel na mesma linha), evitando que o kernel recuse montar o novo `ext4` com flags do sistema de arquivos antigo. Quando a origem já é `ext4`, `extraargs` e `extraboardargs` nunca são tocados.
   - Nenhum arquivo `.bak` é deixado dentro da imagem; o conteúdo integral de antes e depois vai para o arquivo de log da sessão.
3. **`/etc/fstab` (na partição `ROOTFS`):**
   - Substituído pelo template padronizado para o layout duplo (o `fstab` original é registrado no log antes da alteração, junto com diagnóstico de correspondência de `UUID`/`LABEL`):
     ```fstab
     # <file system> <mount point> <type> <options> <dump> <pass>
     tmpfs /tmp tmpfs defaults,nosuid 0 0
     UUID=<novo-uuid-rootfs> / ext4 defaults,noatime,commit=120,errors=remount-ro 0 1
     UUID=<novo-uuid-boot> /boot vfat defaults,noatime,umask=0077 0 2
     ```
   - `commit=120` acompanha o intervalo padrão do Armbian para reduzir desgaste em memórias flash (SD/eMMC), e `umask=0077` restringe permissões de `/boot` em FAT32 apenas ao `root`.
4. **Materialização de symlinks e limpeza de metadados em `/boot`:**
   - Como FAT32 não suporta links simbólicos, symlinks relativos típicos do Armbian em `/boot` (`Image`, `uInitrd`, `dtb`, etc.) são copiados como seus arquivos/diretórios de destino (`rsync -rtL --no-owner --no-group --no-perms`).
   - Se o `/boot` original vinha de uma partição `ext2`/`ext4`, `lost+found` é excluído; se vinha de uma partição `vfat`, pastas criadas pelo Windows (`System Volume Information`, `$RECYCLE.BIN`, `RECYCLER`, `RECYCLED`, `FOUND.000`...) são ignoradas.

### O que é preservado da imagem original

- **A imagem original em `original-images/`:** anexada exclusivamente com `losetup -r` e montada com `mount -o ro` — nenhum byte do arquivo de entrada é alterado.
- **Área de boot antes da primeira partição (MBR boot code + MBR gap):**
  - Quando a primeira partição original começa após o setor `1` (por exemplo, no setor `8192` / `4 MiB` ou `32768` / `16 MiB`, onde imagens Armbian armazenam SPL/U-Boot), o script copia o código de boot do MBR (`bytes 0–439`, preservando intactos os `bytes 440–511` com a assinatura do novo disco e a nova tabela de partições) e todos os setores `1` até `SRC_P1_START - 1`, verificando ambas as regiões byte a byte com `cmp`.
  - A `p1` da nova imagem começa exatamente no mesmo setor inicial da imagem original (respeitando o alinhamento mínimo no setor `2048` / `1 MiB`).
- **Características do `ext4` (`features`, tamanho de bloco e tamanho de inode):**
  - Quando o `ROOTFS` original é `ext4`, o script lê `dumpe2fs -h` e formata a nova `ROOTFS` com `mkfs.ext4 -O none,<features>` usando exatamente as mesmas *features*, tamanho de bloco e tamanho de inode da imagem original — impedindo que um `e2fsprogs` mais novo no PC ative recursos desconhecidos pelo kernel da placa ARM.
  - Quando o `ROOTFS` original é `f2fs`, `xfs` ou `nilfs2`, aplica um perfil conservador de `ext4` compatível com kernels Linux desde `3.18` (omitindo *features* recentes como `orphan_file` e `metadata_csum_seed`).
  - Nos dois cenários, `probe_ext4_features` testa cada *feature* com `mkfs.ext4 -n` no PC host e remove automaticamente apenas o que um `e2fsprogs` mais antigo do PC não souber criar, informando na tela de revisão e no log.
- **Permissões, donos numéricos, ACLs, xattrs e hard links do `ROOTFS`:** copiados integralmente via `rsync -aAXH --numeric-ids --exclude='/boot/*' --exclude='/lost+found'` (mantendo o diretório `/boot` vazio na raiz como ponto de montagem).

---

## 🔧 Detalhes Técnicos e Garantias de Segurança

### Layout MBR gerado

| Região / Partição | Tipo MBR / FS | Rótulo padrão | Início (setores de `512` B) | Tamanho / Fim | Flags / Observações |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **MBR + Área de Boot** | Código MBR + raw | — | Setor `0` (`bytes 0–439`) e `1 .. P1_START - 1` | Até `P1_START - 1` | Copiado da origem e validado com `cmp` (`bytes 440–511` pertencem à nova tabela MBR). |
| **Partição 1 (`p1`)** | `0x0c` (W95 FAT32 LBA) / `FAT32` | `BOOT` *(editável, 1–11 chars)* | `max(SRC_P1_START, 2048)` | `256 MiB` ou `512 MiB` | Flag `boot` (`*`) ativa; formatada explicitamente com `mkfs.vfat -F 32`. |
| **Partição 2 (`p2`)** | `0x83` (Linux) / `ext4` | `ROOTFS` *(editável, 1–16 chars)* | `P1_START + BOOT_SECTORS` | Até o final da imagem | Formatada com `mkfs.ext4 -O none,...` usando os traits da origem ou perfil conservador. |

Como o `fdisk` interativo pode retornar código `0` mesmo ao rejeitar um setor fora de faixa, o script relê a tabela gravada (`fdisk -l -o Boot,Start,Sectors,Id`) e confirma que a contagem de partições, flag de boot, setores iniciais, tamanho e tipo `0x0c` coincidem exatamente com o solicitado antes de continuar.

### Medição de espaço e redimensionamento automático

Antes de criar qualquer arquivo, o repacker executa `rsync --dry-run --stats` com os mesmos arrays de opções da cópia real (`Total transferred file size`, que contabiliza arquivos com *hard links* uma única vez):

- **`BOOT`:** considera utilizáveis **`95%`** da partição escolhida (reserva para tabelas FAT e arredondamento de clusters).
- **`ROOTFS`:** calcula `dados + (2048 bytes × arquivos regulares) + (4096 bytes × diretórios) + 256 MiB de folga livre` e compara contra **`95%`** da capacidade bruta da `p2` (reserva para tabela de inodes e journal do `ext4`).
- Se o `ROOTFS` couber no tamanho original do arquivo `.img`, o tamanho total da imagem é mantido; se não couber, o novo tamanho mínimo é calculado com divisão inteira arredondada para o próximo `MiB` exato (respeitando o teto de `2 TiB` do MBR) e oferecido ao usuário antes da criação.

### Travas de segurança e integridade

- **Instância única (`flock`):** trava atômica em `/tmp/armbian-amlogic-image-repacker.lock` via descritor de arquivo `200` (liberada automaticamente pelo kernel mesmo em caso de `SIGKILL`).
- **Sondagem sem cache (`blkid -p`):** todas as leituras de `PTTYPE`, `TYPE`, `UUID` e `LABEL` ignoram o cache do `blkid`, evitando leituras residuais de *loop devices* recém-reutilizados.
- **Liberação assistida de imagens em uso (`ensure_image_free`):** verifica via `losetup -j` se a imagem de entrada (ou uma imagem de saída existente que será substituída) já está anexada ou montada — inclusive subvolumes e *bind mounts* — e oferece desmontar sem `umount -l`, listando os processos (`PID` e nome via `/proc`) caso algum ponto de montagem esteja ocupado.
- **Proteção contra sobrescrita da origem (`-ef`) e remoção de imagens incompletas (`IMAGE_IN_PROGRESS`):** bloqueia qualquer caminho de saída que aponte para o mesmo inode da imagem original; se ocorrer erro, `SIGINT` (`Ctrl+C`), `SIGTERM` ou queda de sessão SSH (`SIGHUP`) durante a construção, o handler `on_exit` ignora novos sinais durante o flush, desmonta tudo e **apaga o arquivo `.img` incompleto** para que ninguém grave uma imagem quebrada por engano.
- **Desmontagem verificada e `fsck` obrigatório no caminho de sucesso:** executa `sync` e desmonta todos os pontos de montagem **sem fallback *lazy*** (`unmount_checked`), roda `fsck.vfat -n` na `p1` e `e2fsck -fn` na `p2`, desanexa os *loop devices*, calcula o `SHA-256` sobre os bytes finais e devolve a posse do `.img` e do `.log` ao usuário que chamou o `sudo` (`SUDO_UID:SUDO_GID`).

---

## 💻 Compatibilidade, Limitações e Ambientes Testados

- **Sistema operacional do PC host:** desenvolvido e testado para **Debian** e **Ubuntu** (e derivados). Funciona em outras distribuições Linux modernas com `bash >= 4.3`, `util-linux` (`fdisk`, `losetup -P`, `findmnt`, `blkid -p`), `e2fsprogs`, `dosfstools`, `rsync`, `diffutils`, `dialog` e `udev`.
- **Execução em WSL2 / containers:** requer kernel com suporte a *loop devices* particionados, `udev` funcional (ou criação automática dos nós `/dev/loopXpY`) e módulos de sistema de arquivos habilitados (`vfat`, `ext4` e, caso converta imagens de outros formatos, `f2fs`, `xfs` ou `nilfs2` presentes em `/proc/filesystems`).
- **Dispositivos e imagens-alvo validados:** validado com imagens Armbian voltadas a dispositivos Amlogic das famílias `GXL` (`S905X`), `G12A` (`S905X2`), `SM1` (`S905X3`) e `SC2` (`S905X4`), em conjunto com [`amlogic-bootscripts-Armbian`](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian) e [`armbian-install-amlogic`](https://github.com/pedrohrigolin/armbian-install-amlogic).
- **Limitações conhecidas:**
  - Ao converter o `ROOTFS` de `f2fs`, `xfs` ou `nilfs2` para `ext4`, o kernel/initramfs da imagem Armbian precisa ter suporte a `ext4` habilitado (padrão nos kernels oficiais do Armbian; kernels customizados sem `CONFIG_EXT4_FS` não iniciarão);
  - Sistemas `f2fs` e `nilfs2` montados em modo somente leitura (`losetup -r` + `mount -o ro`) são lidos a partir do seu último *checkpoint* gravado, sem replay de dados não comitados;
  - Imagens que usam apenas `extlinux.conf`, sem `armbianEnv.txt`, são recusadas. SBCs Amlogic não foram testadas em hardware.  
  - A família Amlogic `GXBB` (`S905` de 1ª geração) e placas que exijam formatos de partição proprietários fora de MBR `FAT32 + ext4` podem demandar ajustes específicos de bootloader não cobertos por este script.

---

## 🩺 Logs, Solução de Problemas e Como Abrir uma Issue

### Logs de sessão

Toda execução grava um log completo em `logs/armbian-repacker_YYYYMMDD_HHMMSS.log` (nada é despejado sobre a interface `dialog`, e as mensagens do kernel no console de texto são silenciadas temporariamente com `dmesg -n 1` e restauradas ao sair). A rotação automática mantém sempre os **10 logs mais recentes**.

### Problemas comuns

- **`CRITICAL ERROR: command(s) not found` mesmo com os pacotes instalados:** você provavelmente entrou como root usando `su` (sem o hífen), herdando um `PATH` sem `/sbin` e `/usr/sbin`. Execute com `sudo ./armbian-amlogic-image-repacker.sh` ou inicie a sessão root com `su -`.
- **`No .img files found`:** verifique se o arquivo está diretamente dentro de `original-images/` (sem subpastas) e se já foi descompactado (`.img`, e não `.img.xz` ou `.img.gz`).
- **`the filesystem of the original image was not cleanly unmounted` (ou falha de `mount -o ro` em `xfs`/`f2fs`/`nilfs2`):**
  1. Confira em `/proc/filesystems` (ou com `sudo modprobe f2fs` / `xfs` / `nilfs2`) se o kernel do seu PC suporta o filesystem da origem;
  2. Se a imagem foi encerrada de forma suja, faça uma **cópia** do arquivo `.img`, anexe a cópia com `sudo losetup -fP --show copia.img`, repare a partição com a ferramenta apropriada (`e2fsck -fp`, `xfs_repair`, `fsck.f2fs`), desanexe com `sudo losetup -d /dev/loopX` e rode o repacker sobre a cópia reparada.
- **`the /boot of the original image has symbolic links that cannot be copied`:** o `/boot` da imagem contém um link simbólico quebrado ou com caminho absoluto (`/algo`). Corrija o link na imagem de origem para usar caminho relativo dentro de `/boot`.

### Como abrir uma Issue

Encontrou um bug ou comportamento inesperado? Abra um relato em **[GitHub Issues](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/issues)** incluindo:

1. **Modelo do dispositivo / placa e SoC** (ex.: TV Box `HTV H8` — Amlogic `S905X4`, SBC, etc.);
2. **Imagem de origem utilizada** (nome exato do arquivo Armbian, versão/kernel, se é oficial ou customizada e seu layout de partições/filesystems);
3. **Ambiente do PC host** (distribuição Linux, versão do kernel e se está rodando nativo, VM ou WSL2);
4. **Log completo da sessão** gerado em `logs/armbian-repacker_YYYYMMDD_HHMMSS.log` (e o que apareceu na tela ou no console UART, caso o problema seja no boot pós-repack).

Para dúvidas gerais, ideias ou testes em novos cenários, utilize **[GitHub Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions)**.

---

## 👥 Autores e Contribuições

- **[Pedro Rigolin](https://github.com/pedrohrigolin)** — Autor principal e mantenedor
- **[Fábio Haruo](https://github.com/Haruo09)** — Coautor principal

Contribuições com correções de bugs, melhorias de código e aprimoramentos na documentação bilíngue são bem-vindas. Antes de abrir um Pull Request, leia as regras de estilo, validação (`bash -n` e `shellcheck -S warning`) e escopo no **[Guia de Contribuição (CONTRIBUTING.md)](CONTRIBUTING.md)**.

---

## 🙏 Agradecimentos

Agradecimento especial à **Receita Federal**, ao **IFSP — Campus Salto** e ao **[Projeto TVBox](https://github.com/projetotvbox)** por disponibilizarem os equipamentos, cederem empréstimos e proporcionarem a oportunidade de desenvolver este projeto.

Referências técnicas importantes estudadas ou utilizadas ao longo do desenvolvimento:
- **[Armbian](https://www.armbian.com/)** e **[Armbian Build Framework (`armbian/build`)](https://github.com/armbian/build)** — sistema base, lógica de particionamento (`partitioning.sh`), opções de sistemas de arquivos e convenções de `armbianEnv.txt`;
- **[Das U-Boot — Amlogic Boot Flow](https://docs.u-boot.org/en/latest/board/amlogic/boot-flow.html)** — documentação do fluxo de inicialização e da área anterior à primeira partição em SoCs Amlogic;
- **[devmfc](https://github.com/devmfc)** e **[pedrohrigolin/amlogic-bootscripts-Armbian](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian)** — scripts de inicialização (`autoscripts` e `boot.scr`) para boot em partição FAT32 em dispositivos Amlogic;
- **[ophub/amlogic-s9xxx-armbian](https://github.com/ophub/amlogic-s9xxx-armbian)** — estudado como referência inicial do ecossistema Amlogic.

---

## 📄 Licença e Aviso Legal

Copyright (C) 2026 Pedro Rigolin e Fábio Haruo.

Este projeto é distribuído sob a licença **GNU General Public License v2.0 or later (`GPL-2.0-or-later`)** — consulte o texto integral em [LICENSE](LICENSE).

**Aviso legal:** Este software manipula imagens de disco, dispositivos de *loop*, tabelas de partições e sistemas de arquivos com privilégios de `root`. Embora opere sobre arquivos `.img` e monte a imagem original exclusivamente em modo somente leitura, mantenha sempre backup dos seus arquivos originais e confira atentamente a tela de revisão antes de iniciar o processo. O software é fornecido "no estado em que se encontra", sem garantias de qualquer natureza, sendo o uso de inteira responsabilidade do usuário.
