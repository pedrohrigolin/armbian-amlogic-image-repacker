# Guia de Contribuição

> **Language / Idioma:** [English](CONTRIBUTING.en.md) | **[🟢 Português]**

Obrigado por contribuir com o **`armbian-amlogic-image-repacker`**. Este guia define o escopo do projeto, os padrões técnicos exigidos para alterações no script e na documentação bilíngue, o fluxo de Pull Request e como relatar bugs em [Issues](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/issues) ou tirar dúvidas em [Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions).

---

## 1. Escopo do Projeto

O repacker tem um propósito bem delimitado: converter imagens Armbian MBR (`512` bytes/setor) de **1 ou 2 partições** (`BOOT` em `none`, `ext2`, `ext4` ou `vfat`; `ROOTFS` em `ext4`, `f2fs`, `xfs` ou `nilfs2`) para um layout **MBR de partição dupla** com **`BOOT` em FAT32** + **`ROOTFS` em `ext4`**.

> [!IMPORTANT]
> **Antes de propor mudanças estruturais ou novos formatos:**
> - **Dentro do escopo:** correções de bugs, melhorias de robustez/diagnóstico, compatibilidade entre versões de utilitários Linux (`util-linux`, `e2fsprogs`, `dosfstools`, `rsync`, `dialog`) e melhorias na documentação bilíngue.
> - **Fora do escopo por decisão de projeto:** tabelas GPT, imagens UEFI/ESP, `btrfs` (subvolumes), containers LUKS, volumes LVM, root via NFS e injeção de bootloaders/autoscripts específicos de placas (que pertencem aos repositórios [`amlogic-bootscripts-Armbian`](https://github.com/pedrohrigolin/amlogic-bootscripts-Armbian) e [`armbian-install-amlogic`](https://github.com/pedrohrigolin/armbian-install-amlogic)).
> - Caso queira discutir uma ideia antes de escrever código, abra um tópico em **[GitHub Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions)**.

---

## 2. Padrões e Verificações Obrigatórias de Código

Todo o código do repacker vive em [`armbian-amlogic-image-repacker.sh`](armbian-amlogic-image-repacker.sh), estruturado em seções numeradas (`1` a `8`) seguidas de um `MAIN FLOW` linear (onde cada função só chama funções declaradas acima dela).

- **Idioma do código:** escreva nomes de variáveis/funções, comentários, docblocks, textos de `dialog`, mensagens de log e mensagens de commit exclusivamente em **inglês**.
- **Análise estática obrigatória:** toda alteração no script deve passar sem erros e sem avisos em:
  ```bash
  bash -n armbian-amlogic-image-repacker.sh
  shellcheck -S warning armbian-amlogic-image-repacker.sh
  ```
- **Docblocks completos em todas as funções:** mantenha um bloco `#` imediatamente acima de cada função descrevendo o que ela faz e por quê (decisões, restrições e armadilhas), seguido dos campos aplicáveis: `Arguments:`, `Globals read:`, `Globals modified:`, `Outputs:`, `Returns:` e `Aborts:`.
- **Variáveis locais e captura de status:** declare variáveis internas às funções com `local` e separe a declaração da atribuição ao capturar saída de comandos (`local out` seguido de `out=$(...)`), para nunca mascarar o código de retorno. Funções que abortam via `dialog_throw_error` jamais devem ser chamadas dentro de subshells `$(...)`.
- **Logging:** nada deve ser impresso diretamente em `stdout`/`stderr` durante a execução da TUI (a tela pertence ao `dialog`; avisos pós-encerramento usam `EXIT_NOTE`). Utilize as funções do script (`log`, `log_debug`, `log_warn`, `log_error`, `log_var` e `log_header`).
- **Dimensionamento de diálogos (`dialog_size`):** nunca passe dimensões fixas diretamente ao `dialog`. Chame `dialog_size <altura> <largura> [altura_lista]` fora de `$(...)` e expanda `"${DIALOG_SIZE[@]}"` na chamada ao `dialog`, mantendo `--backtitle "$BACKTITLE"` e testando em terminal `80x24`.
- **Invariantes de segurança inegociáveis:**
  - Nunca abra, anexe ou monte a imagem original com permissão de escrita (`losetup -r` e `mount -o ro` sempre);
  - Use `blkid -p` para evitar leituras de cache em *loop devices* reutilizados;
  - Preserve a validação de *features* com `probe_ext4_features` e a releitura da tabela MBR escrita pelo `fdisk`;
  - Nunca use `umount -l` no caminho de sucesso (`unmount_checked` exige desmontagem limpa antes de `verify_new_filesystems` com `fsck.vfat -n` e `e2fsck -fn`);
  - Mantenha `IMAGE_IN_PROGRESS` e o handler `on_exit` garantindo remoção de qualquer imagem incompleta em caso de erro ou sinal (`INT`, `TERM`, `HUP`).

---

## 3. Contribuindo com Documentação

- **Paridade bilíngue obrigatória:** toda alteração de documentação deve atualizar os dois idiomas no mesmo Pull Request (`README.md` ↔ `README.en.md` e `CONTRIBUTING.md` ↔ `CONTRIBUTING.en.md`).
- **Unidades e formatação:** utilize sempre unidades binárias exatas (`KiB`, `MiB`, `GiB`, `TiB`) e setores de `512` bytes. Mantenha alertas GitHub (`> [!NOTE]`, `> [!WARNING]`, `> [!IMPORTANT]`) separados por texto normal (nunca consecutivos nem aninhados).
- **Links e âncoras:** confira todas as âncoras `#...` do sumário nos dois idiomas, pois os *slugs* gerados em português e em inglês são diferentes.

---

## 4. Fluxo de Pull Request e Padrão de Commits

### Passo a passo

1. Faça um fork de `https://github.com/pedrohrigolin/armbian-amlogic-image-repacker` e clone localmente:
   ```bash
   git clone https://github.com/<seu-usuario>/armbian-amlogic-image-repacker.git
   cd armbian-amlogic-image-repacker
   ```
2. Crie uma branch temática a partir de `main` (ex.: `fix/fstab-check`, `feat/improve-mount-diagnostics`, `docs/clarify-requirements`).
3. Faça suas alterações, valide com `bash -n` e `shellcheck -S warning` e teste com imagens reais e cenários de erro/cancelamento.
4. Envie a branch para o seu fork (`git push origin <sua-branch>`) e abra um Pull Request apontando para `main` em `pedrohrigolin/armbian-amlogic-image-repacker`.

### Padrão de mensagens de commit

Os commits seguem **Conventional Commits** em **inglês** (`feat:`, `fix:`, `refactor:`, `docs:`, `chore:`), com título conciso no imperativo e corpo explicando claramente o que mudou e por quê:

```text
fix: strip foreign root options on conversion and harden mount checks

- Remove rootflags and rootfstype from extraargs and extraboardargs when
  converting a non-ext4 ROOTFS to ext4, keeping all other kernel parameters
- Match whole-device bind mounts and subvolumes in list_loop_mounts
- Bypass the blkid cache with -p when probing PTTYPE in read_source_layout
```

### Checklist antes de enviar o PR

- [ ] `bash -n armbian-amlogic-image-repacker.sh` e `shellcheck -S warning armbian-amlogic-image-repacker.sh` executados sem erros nem avisos
- [ ] Nenhum arquivo `.img`, `.log`, `.bak` ou script auxiliar de teste local incluído no commit (`git status` limpo)
- [ ] Testado com imagem Armbian real (incluindo verificação da imagem gerada e boot no dispositivo quando aplicável)
- [ ] Docblocks atualizados nas funções criadas ou alteradas
- [ ] Paridade PT-BR ↔ EN mantida caso a documentação tenha sido alterada

---

## 5. Reportando Bugs e Usando o Discussions

- **Relatos de bug:** abra uma issue em **[GitHub Issues](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/issues)** informando:
  1. Modelo do dispositivo / placa e SoC (ex.: `HTV H8` — Amlogic `S905X4`);
  2. Imagem Armbian de origem (nome do arquivo, versão/kernel e layout de partições/filesystems);
  3. Ambiente do PC host (distribuição Linux, kernel e se roda nativo, VM ou WSL2);
  4. Log completo da sessão em `logs/armbian-repacker_YYYYMMDD_HHMMSS.log` e passos exatos para reproduzir.
- **Dúvidas, sugestões e discussões técnicas:** utilize **[GitHub Discussions](https://github.com/pedrohrigolin/armbian-amlogic-image-repacker/discussions)**.
