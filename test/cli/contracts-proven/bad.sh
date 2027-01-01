# The lines of never.lmn that say BAD and that `limen check --prove` finds
# nothing wrong with: none.
limen check --prove never.lmn 2>&1 | sed -n 's/^  --> never.lmn:\([0-9]*\):.*/\1/p' | sort -u > found
awk '/BAD, two lines up/ { print NR - 2; next } /\/\/ BAD/ { print NR }' never.lmn | sort -u > bad
comm -23 bad found
echo "$(wc -l < bad | tr -d ' ') claims"
