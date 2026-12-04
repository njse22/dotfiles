#!/usr/bin/env bash
set -euo pipefail

dest="${1:-}"
if [ -z "$dest" ]; then
  echo "uso: new-deck.sh <carpeta-destino>" >&2
  exit 1
fi

# shortcut: ruta fija al template, define CLEANDECK_TEMPLATE si el repo se mueve
template="${CLEANDECK_TEMPLATE:-../template}"

if [ ! -f "$template/main.tex" ]; then
  echo "no encuentro el template en: $template" >&2
  exit 1
fi

if [ -e "$dest/main.tex" ]; then
  echo "ya existe $dest/main.tex; usa otra carpeta o edita esa copia" >&2
  exit 1
fi

mkdir -p "$dest"
for item in main.tex palette.tex assets.tex latexmkrc texmf resources; do
  cp -r "$template/$item" "$dest/"
done

echo "Deck creado en $dest"
echo "Siguiente: edita palette.tex, assets.tex y main.tex; compila con latexmk -pdf main.tex"
