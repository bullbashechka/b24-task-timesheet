#!/bin/bash
# Measures the timesheet check of the report «ГЕМ. Проверка табеля с ИИ» (stage 24.1): batches of N rows, C requests at once.
# Rows are lines of text files (only anonymized or invented rows: real timesheets never go to OpenAI before acceptance).
# Usage: scripts/openai-bench.sh <rules.txt> <formulations.txt> <batch size> <concurrency> <effort> <out dir> <rows file>...
# The formulations file has one formulation per line; they get the codes Ф1, Ф2, ...
# Answers go to <out dir> (keep it under .local/, outside git); stdout gets only counts, seconds and tokens.
set -uo pipefail
. "$(dirname "$0")/common.sh"

RULES="${1:?rules}"; FORMS="${2:?formulations}"; SIZE="${3:?batch size}"; CONC="${4:?concurrency}"
EFFORT="${5:?effort}"; OUT="${6:?out dir}"; shift 6
[ $# -gt 0 ] || { echo "Нет файлов строк" >&2; exit 2; }
MODEL="${MODEL:-gpt-5.6-luna}"; MAXTOK="${MAXTOK:-6000}"
mkdir -p "$OUT"; rm -f "$OUT"/batch-*.json "$OUT"/answer-*.json "$OUT"/stat-*.txt

# Instructions: rules, then the formulations as one compact JSON array (the same for every request: OpenAI caches it).
FORMS_JSON="$(tr -d '\r' < "$FORMS" | jq -R -s -c 'split("\n") | map(select(length > 0)) | to_entries | map({code: ("Ф" + ((.key + 1) | tostring)), text: .value})')"
INSTR="$OUT/instructions.txt"
{ tr -d '\r' < "$RULES"; printf '\n# Список стандартных формулировок\n%s\n' "$FORMS_JSON"; } > "$INSTR"
SCHEMA='{"type":"object","additionalProperties":false,"required":["results"],"properties":{"results":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","Исправленное_Содержание","Незаполненные_места"],"properties":{"id":{"type":"integer"},"Исправленное_Содержание":{"anyOf":[{"type":"string"},{"type":"null"}]},"Незаполненные_места":{"type":"array","items":{"type":"string"}}}}}}}'

# All rows, split into batches.
ALL="$OUT/rows.txt"; cat "$@" | tr -d '\r' | sed '/^[[:space:]]*$/d' > "$ALL"
TOTAL="$(wc -l < "$ALL" | tr -d ' ')"
split -l "$SIZE" -d -a 3 "$ALL" "$OUT/part-"
N=0
for P in "$OUT"/part-*; do
  jq -R -s -c 'split("\n") | map(select(length > 0)) | to_entries | map({id: .key, text: .value})' < "$P" > "$OUT/batch-$N.input"
  jq -n --arg model "$MODEL" --arg effort "$EFFORT" --argjson max "$MAXTOK" --argjson schema "$SCHEMA" \
    --rawfile instructions "$(native_path "$INSTR")" --rawfile input "$(native_path "$OUT/batch-$N.input")" '
    {model: $model, instructions: $instructions, input: $input, store: false, max_output_tokens: $max,
     reasoning: {effort: $effort}, text: {format: {type: "json_schema", name: "timesheet_check", strict: true, schema: $schema}}}' \
    > "$OUT/batch-$N.json"
  rm -f "$P"; N=$((N + 1))
done

one() {
  local I="$1" S E
  S=$(date +%s.%N)
  "$ROOT/scripts/openai.sh" responses "@$OUT/batch-$I.json" --save "$OUT/answer-$I.json" --max-time 120 >/dev/null 2>"$OUT/stat-$I.txt"
  E=$(date +%s.%N)
  echo "$S $E" >> "$OUT/stat-$I.txt"
}
export -f one; export OUT ROOT
START=$(date +%s.%N)
seq 0 $((N - 1)) | xargs -P "$CONC" -I{} bash -c 'one {}'
END=$(date +%s.%N)

# Summary: wall time, seconds per request, tokens, answers that do not match the batch.
BAD=0; IN=0; CACHED=0; OUTTOK=0; REAS=0; SECS=""; FIXED=0; PLACES=0
for I in $(seq 0 $((N - 1))); do
  A="$OUT/answer-$I.json"
  SECS="$SECS $(grep -o 'HTTP [0-9]* [0-9.]*' "$OUT/stat-$I.txt" | awk '{print $3}')"
  if ! jq -e '.status == "completed"' "$A" >/dev/null 2>&1; then BAD=$((BAD + 1)); continue; fi
  IN=$((IN + $(jq '.usage.input_tokens' "$A"))); CACHED=$((CACHED + $(jq '.usage.input_tokens_details.cached_tokens' "$A")))
  OUTTOK=$((OUTTOK + $(jq '.usage.output_tokens' "$A"))); REAS=$((REAS + $(jq '.usage.output_tokens_details.reasoning_tokens' "$A")))
  TXT="$(jq -r '[.output[] | select(.type == "message") | .content[] | select(.type == "output_text") | .text] | join("")' "$A")"
  EXPECT="$(jq -c '[.[].id] | sort' "$OUT/batch-$I.input")"
  GOT="$(printf '%s' "$TXT" | jq -c '[.results[].id] | sort' 2>/dev/null || echo bad)"
  if [ "$GOT" != "$EXPECT" ]; then BAD=$((BAD + 1)); continue; fi
  FIXED=$((FIXED + $(printf '%s' "$TXT" | jq '[.results[] | select(."Исправленное_Содержание" != null)] | length')))
  PLACES=$((PLACES + $(printf '%s' "$TXT" | jq '[.results[] | select((."Незаполненные_места" | length) > 0)] | length')))
done
printf 'строк %s, пачка %s, запросов %s, одновременно %s, уровень %s\n' "$TOTAL" "$SIZE" "$N" "$CONC" "$EFFORT"
awk -v s="$START" -v e="$END" 'BEGIN{printf "всего секунд: %.1f\n", e-s}'
echo "$SECS" | awk '{n=0;t=0;m=0;for(i=1;i<=NF;i++){n++;t+=$i;if($i>m)m=$i} if(n) printf "секунд на запрос: среднее %.1f, максимум %.1f\n", t/n, m}'
printf 'токены: вход %s (из кэша %s), выход %s (рассуждение %s)\n' "$IN" "$CACHED" "$OUTTOK" "$REAS"
awk -v i="$IN" -v c="$CACHED" -v o="$OUTTOK" 'BEGIN{printf "цена, $: %.4f\n", (i-c)*0.2/1e6 + c*0.02/1e6 + o*1.2/1e6}'
printf 'неразобранных пачек: %s; строк с исправлением: %s; строк с местами: %s\n' "$BAD" "$FIXED" "$PLACES"
