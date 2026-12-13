# MochiSSH — panel flotante de conexiones SSH e infraestructura

Diseño aprobado en conversación el 2026-12-07. Opción **A**: una sola
`Mochi.window`, una sola `Mochi.view`. Estilo **Framed**. Entrega en dos
pasadas: núcleo primero, acciones de riesgo después.

## Intención y por qué

Trabajar con servidores hoy significa recordar aliases, IPs, puertos y qué
grupo de Ansible tenía cada cosa, y saltar entre `~/.ssh/config`, el inventario
y una terminal. MochiSSH junta esas fuentes en un panel que se abre con
`:MochiSSH`, muestra el estado real de cada host (latencia, sesión de tmux,
túnel) sin conectarse, y deja conectar, tunelizar o inspeccionar desde ahí
mismo. La UI no puede bloquear Neovim: todo lo que toca red es asíncrono.

## Objetivos

- Descubrir hosts de `~/.ssh/config` (con `Include`), de inventarios Ansible
  (`.ini`, `hosts.yml`/`hosts.yaml`) y del historial de uso propio; agruparlos
  y ordenar los recientes arriba.
- Ver estado por host sin conectar: latencia TCP al puerto SSH, sesión de tmux
  con ese alias, túnel abierto.
- Inspector con todos los datos de conexión y telemetría SSH bajo demanda
  (`uptime`, carga, RAM, disco `/`, servicios `docker`/`zabbix-agent`) con
  barras de progreso.
- Acciones con tecla: conectar en Neovim, conectar/adjuntar en tmux, copiar
  `ssh ...`, abrir `~/.ssh/config` en la línea del host.
- La UI responde siempre: 60 fps, sin `vim.fn.system` ni SSH síncrono.

## No objetivos

- No reemplaza `fzf-lua`, `Snacks`, NERDTree ni `oil.nvim`; no agrega
  dependencias nuevas.
- No es un cliente SSH: `ssh`, `tmux`, `rsync` y `netrw` hacen el trabajo.
- No guarda claves, contraseñas ni passphrases.
- No conecta solo, ni sondea hosts fuera de la lista visible.

## Anti-objetivos

- Un panel que congela Neovim al abrir o al refrescar (cualquier llamada
  bloqueante lo vuelve un fracaso, aunque se vea bien).
- Perder el estado de túneles al reiniciar Neovim, o matar un PID que ya no es
  nuestro.
- Romper `~/.ssh/config` o el inventario: MochiSSH solo lee.
- Una UI que se desborda o se corta a 80×24.

## Restricciones (verificadas en esta máquina)

- `mochi.nvim` 0.13.0 instalado, `lazy = false`, motor OK.
- No existe `~/.ssh/config`; no hay inventarios en el cwd; `ansible` no está
  instalado (`ansible-inventory` no se puede usar). La verificación usa
  fixtures y rutas configurables.
- `ssh`, `tmux`, `rsync` presentes. Neovim 0.12. `oil.nvim` no instalado.
- El repo es la config (`~/.config/nvim` → symlink a `nvim/`), sin
  build/test/lint. `:MochiSSH` no puede pisar `<leader>sh`, que ya es
  `:terminal`.

## Enfoques considerados

| Enfoque | Qué es | Contra | Veredicto |
| --- | --- | --- | --- |
| **A. Una ventana, una vista** | Flex fila: header, lista izquierda, inspector derecho; sub-modal absoluto dentro de la misma vista | Un solo buffer: el scroll es lógico (ventana de filas), no nativo | **Elegido** |
| B. `Mochi.layout` con tres ventanas | Lista, inspector y log en ventanas separadas con borde y título | Tres buffers, tres focos, sincronización de selección entre vistas | Descartado |
| C. `Mochi.picker` para hosts + inspector aparte | Fuzzy y navegación gratis | El picker no sostiene árbol de grupos, badges ni marcas múltiples | Descartado |

## Decisiones

### Ubicación y arranque

```
nvim/lua/mochi-ssh/init.lua            -- API pública, :MochiSSH, toggle(), setup()
nvim/lua/mochi-ssh/config_parser.lua   -- ssh_config + inventarios -> lista de hosts
nvim/lua/mochi-ssh/health_check.lua    -- TCP async, tmux, túneles
nvim/lua/mochi-ssh/tunnels.lua         -- alta/baja de túneles y PIDs
nvim/lua/mochi-ssh/ui.lua              -- ventana, vista, señales, teclas
nvim/plugin/mochi-ssh.lua              -- require("mochi-ssh").setup()
```

`setup()` crea el comando `:MochiSSH` y exporta
`require("mochi-ssh").toggle()`. `toggle()` cierra si está abierto, abre si no.

### Modelo de datos

Un host es una tabla plana; los ids son estables y legibles:

```lua
{
  id = "web01",            -- alias de ssh config, o host del inventario
  alias = "web01",
  hostname = "10.0.0.5",   -- HostName, o ansible_host, o el alias
  user = "deploy",         -- User, o ansible_user, o nil (= ssh decide)
  port = 2222,             -- Port, o ansible_port, o 22
  key = "~/.ssh/id_web",   -- IdentityFile resuelto, o nil
  proxy_jump = "bastion",  -- ProxyJump, o nil
  groups = { "produccion" },   -- grupos de Ansible; vacío si viene de ssh
  source = "ssh"|"ansible",
  file = "/home/u/.ssh/config", line = 42,
  vars = { ... },          -- variables ansible_* del inventario, sin secretos
  recent = 0,              -- marca de uso, para ordenar
  health = "ok"|"fail"|"pending"|"proxy",
  latency = 12,            -- ms del último check
  tmux = false, tunnel = false,
}
```

Fusión: el alias de ssh config manda. Un host de inventario se fusiona con la
entrada de ssh config si coincide el `id`, el `hostname` o una entrada cuyo
`HostName` sea ese nombre. Lo que falte se completa del inventario; `groups` se
acumula. La lista se deduplica por `id`.

### Descubrimiento

- `~/.ssh/config` (o `$MOCHI_SSH_CONFIG`): parser línea a línea con
  continuación `\`, comentarios `#`, palabras clave sin distinguir mayúsculas.
  Se soportan `Include` (glob, relativo a `~/.ssh` o absoluto, profundidad
  máxima 5) y las directivas `Host`, `HostName`, `User`, `Port`,
  `IdentityFile`, `ProxyJump`. Un bloque `Host` con varios patrones crea una
  entrada por patrón sin comodines; los patrones con `*`/`?`/`!` se ignoran
  (no son hosts con nombre). `Match` se ignora. Primera aparición gana por
  directiva, como hace ssh. Se guarda `file` y `line` del `Host`.
- Inventarios en `vim.fn.getcwd()` más los de `opts.inventory_paths`
  (`inventory.ini`, `hosts.yml`, `hosts.yaml`, y `inventories/**`). INI: grupos
  `[grupo]`, `[grupo:vars]` se ignora, `[grupo:children]` se acumula; línea
  `host clave=valor ...` o `host ansible_host=...`. YAML: subconjunto de
  `all.children.<grupo>.hosts.<host>` con variables planas (`ansible_host`,
  `ansible_user`, `ansible_port`, `ansible_ssh_private_key_file` y el resto a
  `vars`), sin anchors ni listas. `hosts.yml` que no parsea se ignora con un
  aviso en el footer, nunca rompe el panel.
- Historial: JSON en `vim.fn.stdpath("state") .. "/mochi-ssh/state.json"`
  (`recent = { [id] = timestamp }`, `tunnels = { { pid, host, kind, spec, since } }`).
  Lectura al abrir; escritura atómica (tmp + rename) al conectar, al crear o
  matar un túnel y al cerrar. Los 5 ids más recientes forman el grupo
  "Recientes" al tope. Es una copia anclada: un host que ya está en el grupo
  "Recientes" no se repite en su grupo propio (la lista se deduplica por `id`
  al renderizar), así que cada host tiene una sola fila seleccionable. Con
  filtro activo no se muestran cabeceras de grupo: la lista se aplana en el
  orden que devuelve el filtro.
- Toda escritura del state file es read-modify-write: se relee el JSON,
  se cambia solo la clave propia (`recent` o `tunnels`) y se reescribe
  entero con tmp + rename. Nunca se pisa el `tunnels` que haya escrito otra
  instancia de Neovim.

### Latencia y estado (todo asíncrono)

- `health_check.watch(hosts, on_result)`: `vim.uv` TCP connect a
  `hostname:port` con timeout 800 ms, máximo 8 en vuelo, cancelable en
  `m.on_cleanup`. Un connect establecido o rechazado cuenta como "el puerto
  responde" (`ok`); timeout/DNS fallido es `fail`. Se re-chequea cada 30 s solo
  las filas visibles y al volver al panel tras una acción.
  Un host con `proxy_jump` no se sondea en directo (mostraría en rojo todo lo
  que vive detrás de un bastión y mentiría): queda en `proxy`, se dibuja `◐`
  en `MochiMuted` con el texto "vía bastión" en el inspector, y no consume
  slots de sondeo. Se re-chequea igual si el tiempo pasa, por si el
  ProxyJump cambió.
- tmux: si `$TMUX` está vacío, no hay badges ni acción `t`.
  `vim.system({ "tmux", "list-windows", "-a", "-F", "#{window_name}" })` en
  background; `tmux = true` si alguna ventana se llama como el alias.
- Túneles: `tunnels.list()` lee el state file y descarta los PIDs muertos
  (`uv.kill(pid, 0)` falla). El badge `tun` sale de ahí.

### UI (Framed)

Ventana centrada: `Mochi.window({ width = min(120, columns - 8), height =
min(34, lines - 6), border = "rounded", title = " MochiSSH ", dim = true,
enter = true, wo = { winhighlight = "NormalFloat:MochiNormal,FloatBorder:MochiBorder,FloatTitle:MochiTitle" } })`.
Vista: `Mochi.view(win, { hide_cursor = true, snap = false, press_key = false })`;
las teclas van por `win:map`, la selección por señal (receta *List moved with
keys*), y las filas siguen siendo `m.button` con `on_press`/`on_hover` para que
el mouse funcione.

Tres zonas en un flex columna:

1. **Header** (sin borde): `m.input` de filtro (`value = filter`, placeholder
   `" filtrar hosts "`, `on_change` re-filtra) a la izquierda; a la derecha
   `● 2 túneles · ● 1 tmux` en `MochiMuted` con los símbolos en `MochiOk`.
   El filtro usa `Mochi.picker.filter(items, query)` sobre un label por host
   (`alias host user grupo`), y conserva el orden que devuelve.
2. **Cuerpo**: flex fila. Panel izquierdo (`grow = 1, basis = 0,
   overflow_x = "hidden"`, borde `rounded`, `MochiBorder`, título en el borde
   con `position = "relative"` + `absolute, top = 0, left = 2`, en
   `MochiAccent` cuando el foco está en la lista): grupos no seleccionables
   (`▾ Recientes`, `▾ produccion`, `▾ ssh config`) y filas de host. Cada fila:
   `▎` de selección + punto de estado (`●` ok / `○` pending / `◐` proxy /
   `✗` fail, en `MochiOk`/`MochiFaint`/`MochiMuted`/`MochiErr`) + alias
   (`MochiStrong`) + `host:puerto`
   y usuario (`MochiMuted`, con `nowrap`/`text_overflow = "…"`) + badges
   (`tmux` en `MochiInfoBadge`, `tun` en `MochiWarnBadge`). Offset de scroll
   como señal; solo se renderizan las filas que entran.
   Panel derecho (`width = "40%"`, `min_width = 0`; borde igual, título
   "Inspector"): datos de conexión en un grid de dos columnas label/valor
   (`ProxyJump`, `IdentityFile`, `User`, `Port`, `HostName`, variables de
   inventario); sección de telemetría con la fila `i Telemetría` (loader
   `dots` mientras corre; después `uptime`, carga, `m.progress` de RAM y de
   `/`, badges de servicio `docker`/`zabbix-agent`); y las acciones de la fase
   vigente como filas `[ ↵ ] Conectar`, `[ t ] Tmux`, `[ c ] Copiar ssh`,
   `[ e ] Editar config`, cada una con su tecla a la derecha.
3. **Footer** (`MochiFaint`, una línea): fuente de los datos y, si algo falló,
   el error; `?` abre la ayuda de teclas (bloque absoluto), `q` cierra.

Estado vacío: icono, "No hay hosts en ~/.ssh/config ni en el inventario" en
`MochiMuted`, y la acción `e Editar config` como salida.

### Teclas

| Tecla | Acción |
| --- | --- |
| `j` / `k` | siguiente/anterior en el panel con foco |
| `<Tab>` / `<S-Tab>` | alterna lista ↔ inspector (el borde del panel enfocado pasa a `MochiAccent`) |
| `<CR>` | conectar en Neovim (acción principal); en el inspector, la acción seleccionada |
| `/` | foco al filtro; `<Esc>` sale del input y vuelve a la lista |
| `i` | telemetría del host seleccionado |
| `t` | conectar/adjuntar en tmux |
| `c` | copiar `ssh ...` al registro `+` |
| `e` | abrir `~/.ssh/config` en la línea del host |
| `q` / `<Esc>` | cerrar (destruye la vista antes de cerrar la ventana) |
| `?` | ayuda de teclas |

### Telemetría

`ssh -o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=0 <args> <comando>`
vía `vim.system`, sin TTY: si el host pide contraseña o passphrase falla rápido
en vez de colgarse, y el error de ssh se muestra en el footer del inspector.
Timeout duro de 10 s con `obj:kill("sigterm")`, siempre cancelable en
`m.on_cleanup`. El comando remoto es un solo `sh -c` con `LC_ALL=C` que imprime
líneas `clave=valor` (`uptime`, `load`, `mem_used mem_total`, `disk_used
disk_total`, `docker`, `zabbix`), sin depender de `python` ni de `ansible`. Un
host `proxy` sí admite telemetría (el túnel lo arma ssh).

### Túneles

`tunnels.lua` entra completo en la fase 1 para **leer**: parseo del state file,
descarte de PIDs muertos, conteo del header y badges `tun`. No crea ni mata
nada (eso es `f`, fase 2). Así el header no miente si hay túneles vivos de otra
sesión, y la fase 2 solo agrega la escritura.

### Acciones, fase 1

Un único constructor de comandos (`config_parser.ssh_args(host)`) alimenta
conectar, tmux, copiar y rsync: `{ "ssh" }` + `-p <port>` si ≠ 22 + `-l <user>`
si hay + `-i <key>` si la entrada lo trae del inventario + `-J <proxy>` si hay
`proxy_jump` + `<hostname>`. Para un host de ssh config se usa
`{ "ssh", alias }` (deja que ssh resuelva alias, `Include` y opciones) y solo
se agregan `-i`/`-J` cuando el dato vino del inventario. `ansible_ssh_common_args`
no se interpreta: si existe, se muestra en el inspector como texto y nada más.

- **Conectar en Neovim**: `botright 12split` + `vim.fn.termopen(ssh_args)`.
  Registra el uso en `recent` antes de abrir. Cierra el panel.
- **tmux**: dentro de tmux, `tmux list-windows -F '#{window_name}'` (solo la
  sesión del cliente actual: nada de saltar a otra sesión por sorpresa) para
  buscar el alias; si existe `select-window -t :<alias>`, si no
  `new-window -n <alias> <comando ssh>`. Todo con `vim.system` y `on_exit`; el
  panel se refresca al volver.
- **Copiar**: `vim.fn.setreg("+", "ssh -p .. user@host")` (sin `-p` si 22) y
  toast de confirmación; si el registro `+` no está disponible, aviso de error.
- **Editar config**: `vim.cmd.edit(file)` + cursor en `line`; si el host vino
  solo del inventario, abre ese archivo en su línea.

### Acciones, fase 2 (implementada)

- **Túneles `f`**: sub-modal dentro de la misma vista con los túneles vivos y
  un botón `[ Matar ]` por fila, un selector `[L] Local` / `[D] SOCKS5` y un
  input para el spec (`8080:localhost:80` o `1080`). Se lanza
  `ssh -N -o ExitOnForwardFailure=yes -o BatchMode=yes`, sin `-f`, con
  `vim.system`; el PID, el host y el spec van al state file. Baja con
  `uv.kill(pid, 15)` tras validar el PID. El spec se valida antes de lanzar.
- **SFTP `s`**: `:edit scp://<alias>/` con `netrw`; para un host solo de
  inventario, `scp://usuario@host/`. Límite conocido: `scp://` de netrw no
  lleva puerto, así que un host con puerto distinto de 22 necesita alias en ssh
  config; queda documentado con `shortcut:`.
- **Broadcast `x`**: input en el sub-modal; se ejecuta en el host seleccionado
  o en los marcados con `<Space>` (máximo 4 en paralelo) y la salida limpia se
  vuelca a un buffer `mochi-ssh://broadcast`, una sección por host. Al enviar,
  el panel se cierra y queda el buffer de salida.
- **Marcas `<Space>`**: alternan el host bajo la selección; el header muestra
  `✓ N` y la fila marcada lleva `✓` en verde. Sin marcas, `x` usa el host
  seleccionado.

### Verificación

- Fixtures: `nvim/tests/fixtures/ssh_config` (con `Include`), `inventory.ini`,
  `hosts.yml`, y `nvim/tests/check.lua`. Rutas por `$MOCHI_SSH_CONFIG` y
  `$MOCHI_SSH_INVENTORY` para no depender de la máquina.
- Latencia determinista y offline: `check.lua` levanta dos servidores TCP con
  `vim.uv` en `127.0.0.1` (uno que acepta, uno cerrado) y apunta los fixtures
  ahí.
- `Mochi.devkit.check()`: dump a 100×30 y 80×24 (bordes, alineación,
  truncado, sin líneas fuera de la ventana), `feed` de cada tecla (`j`, `k`,
  `<Tab>`, `<Space>`, `i`, `c`, `e`, `f`, `x`, `?`, `q`), `leaks()` en cero después de cerrar, y
  errores de `render` como fallo. Un `screenshot` PNG de la pantalla principal
  y del modal de ayuda al final.
- El parser tiene su propio assert-based self-check en el mismo script
  (fixtures → hosts esperados, incluyendo `Include` y fusión con inventario).
- Se corre headless y el exit code importa (`luafile` sale 0 aunque falle):

  ```sh
  cd nvim && nvim --headless \
    -c 'lua local ok, err = xpcall(dofile, debug.traceback, "tests/check.lua"); if not ok then print(err); vim.cmd.cquit() end' \
    -c 'qa!'
  ```

  Telemetría y SSH no se pueden probar sin red: la verificación cubre parser,
  agrupado, filtro, latencia TCP contra los fixtures locales y el render; el
  camino SSH real se prueba a mano una vez contra un host alcanzable.

## Lo que queda al builder

- Redacción final, iconos (code points Nerd Font) y los grupos exactos del
  estilo Framed.
- Forma exacta del comando de telemetría (un solo `sh -c` con
  `LC_ALL=C`, líneas `clave=valor`, sin depender de `python`).
- Cobertura exacta del subconjunto YAML y del INI (si un archivo raro no
  parsea, se ignora con aviso).
- Cómo se ventanea la lista larga (offset por selección, sin scroll nativo).
- Detalles de la fase 2 al implementarla, sin cambiar la estructura de la fase 1.
