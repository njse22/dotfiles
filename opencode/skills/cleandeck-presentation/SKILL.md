---
name: cleandeck Presentation
description: Use when the user asks to create, edit, or compile a presentation, deck, slides, diapositivas, charla, or presentación with LaTeX/Beamer using their cleandeck template. Covers new decks, brand palettes, logos, section cards, code slides, and PDF verification.
---

# Presentaciones con cleandeck

Template por defecto: `$HOME/.config/opencode/skills/cleandeck-presentation/template`.
Ruta alternativa: variable `CLEANDECK_TEMPLATE`.

No armes un Beamer desde cero si este template está disponible.

## Flujo
1. **Preguntas:** debes realizar las siguientes preguntas con las respuestas a estas debes crear las diapositivas  
    - Audiencia: ¿A quién va dirigida la presentación? (ej. ejecutivos, estudiantes, clientes, equipo técnico o público general).
    - Objetivo principal: ¿Qué quieres lograr con las diapositivas? (informar, persuadir, vender una propuesta, capacitar o resumir resultados).
    - Extensión: ¿Cuántas diapositivas necesitas aproximadamente o de cuánto tiempo dispones para exponer?
    - Tono y estilo visual: ¿Qué estilo prefieres (formal, moderno, minimalista, creativo) o qué paleta de colores usar? 
    - Puntos clave y fuentes: ¿Qué subtemas o datos específicos no pueden faltar y si debe basarse en documentos concretos o búsqueda web?
    - si la carpeta `doc/` existe lee las referencias en ella y teniendo en cuenta los documentos en esta genera preguntas adicionales relevantes al contenido de la presentación

2. **Destino**
   - Carpeta vacía o sin `main.tex`: `bash scripts/new-deck.sh <carpeta>` (desde el directorio de esta skill).
   - Carpeta que ya es una copia del template (`palette.tex`, `assets.tex`, `texmf/`): edita ahí.
   - Si el usuario solo pide cambios: trabaja sobre su copia existente.

3. **Marca en dos archivos, nunca en `main.tex`**
   - `palette.tex`: valores de los colores semánticos.
   - `assets.tex`: rutas de logos/imágenes, `\backcovertext` y flags `\uselogo` / `\uselogoalt`.

4. **Contenido en `main.tex`**
   - Conserva el preámbulo, el bloque de portada con `\titlepage` y `\backcover`.
   - Reemplaza las secciones de ejemplo por las diapositivas reales.

5. **Compila desde la raíz del deck**
   ```bash
   latexmk -pdf main.tex
   ```
   Sin `latexmk`:
   ```bash
   TEXINPUTS='./texmf//:' pdflatex main.tex
   TEXINPUTS='./texmf//:' pdflatex main.tex
   ```

6. **Verifica**
   - Código de salida 0 y número de páginas esperado.
   - Renderiza 2–3 páginas y míralas:
     ```bash
     pdftoppm -png -r 70 -f 1 -l 1 main.pdf /tmp/deck-p1
     ```
   - Revisa que títulos no choquen con el logo y que nada se solape con el pie.

7. **Entrega**
   - Deja `main.pdf`.
   - Borra auxiliares con `latexmk -c` (conserva el PDF).

## Paleta

Edita solo los valores en `palette.tex`. Usa estos nombres en todas las diapositivas:

| Color | Uso |
|---|---|
| `primary` | color principal, fondo de secciones y contraportada |
| `secondary` | color secundario, bandas y contraste |
| `accent` | bloques y subitems |
| `success` | bloques de ejemplo / éxito |
| `warning` | bloques de alerta |
| `muted` | gris de apoyo |
| `surface` | gris claro de fondo |
| `ink` | texto |

## Recetas de diapositivas

| Necesidad | Código |
|---|---|
| Portada | bloque existente en `main.tex` con `\titlepage` |
| Índice | `\frame{\tableofcontents}` |
| Sección con color | `\framecard{primary}{Título de sección}` |
| Sección con logo | `\framecardlogo{primary}{Título}` |
| Imagen a pantalla completa | `\frameimage{primary}{\coverimage}{Texto}` |
| Un solo color | `\begin{frame}...\end{frame}` con bloques |
| Código | `\begin{frame}[fragile]` + `lstlisting` |
| Cierre | `\backcover` |

Bloques disponibles: `block` (accent), `exampleblock` (success), `alertblock` (warning).

Logo en portada: usa `\logotitle`. Logos del pie y tarjetas: `\logowhite`. Imagen de ejemplo: `\coverimage`.

## Reglas

- Los colores nuevos se agregan en `palette.tex`; `main.tex` solo usa nombres semánticos.
- Las rutas de imágenes viven en `assets.tex`; `main.tex` usa las macros.
- `texmf/` es el tema: no lo edites salvo que el usuario pida cambiar el diseño global.
- Para código usa `frame [fragile]` + `lstlisting`; `\defverbatim` falla con Beamer reciente.
- Compila siempre desde la raíz del proyecto: `palette.tex` y `assets.tex` se cargan por ruta relativa.

## Dependencias

`latexmk`, `texlive-pictures` (PGF/TikZ) y `texlive-latex-extra` (`textpos`).
Si falta `pgfmath.sty` o `textpos.sty`, avisa al usuario; no cambies el tema para evitarlos.
