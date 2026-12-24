# copygrid

Copy data between two grid storages with the gfal tools. The data goes directly
from storage to storage (third-party copy), never through the local machine.

## Usage

```bash
./list_files.sh LNL_2022/AGATAD_P2_EXP_059 > files.txt   # all files, any depth
./copyMan.sh -n files.txt                                # dry run
./copyMan.sh -c files.txt                                # which files are on tape?
./copyMan.sh files.txt                                   # recall from tape and copy
```

Run the last command again to resume or to retry failed files. `-h` lists the
options of each script.

| File | Purpose |
|---|---|
| `list_files.sh` | list all files below one or more directories |
| `copyMan.sh` | recall files from tape, copy them, verify the ADLER32 checksum |
| `script.sh` | download the IGTF CA certificates to `~/.igtf_ca_cert` |

`copyMan.sh` writes `files.txt.done` (finished files), `files.txt.remaining`
(still to copy) and, with `-c`, `files.txt.tape` (files only on tape).

## Settings

Environment variables, with their defaults:

| Variable | Default |
|---|---|
| `SRC_BASE` | `davs://xfer-archive.cr.cnaf.infn.it:8443/agata` |
| `DST_BASE` | `davs://xfer-archive.cr.cnaf.infn.it:8443/gamma` |
| `OIDC_ACCOUNT` | `alain` (oidc-agent account; empty to use your own token or proxy) |

## Requirements

- gfal2-util with `gfal-copy --copy-mode`, and gfal2 2.21 or later for tape over `davs://`
- `oidc-agent` with an account that has no encryption password: the scripts start the
  agent, load the account and renew the token by themselves (otherwise run `oidc-add` first)
- the storage may require the `storage.stage` token scope for tape recalls
