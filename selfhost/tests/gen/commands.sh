# `limen gen`'s command line, its errors and status; selfhost/check.sh runs
# it here with `limen` and compares what it prints with commands.out.
for args in "" "--zz crontab.yaml" "missing.yaml" "crontab.yaml pets.json" "crontab.yaml -o" "notschema.yaml" "badref.json" "pets.json --version v1" "crontab.yaml --version v9" "crontab.yaml --version v1beta1" "crontab.yaml --client" "pets.json --client"; do
  echo "\$ limen gen $args"
  limen gen $args 2>&1 | sed -n '/^usage:/q;p'
  echo "exit $(limen gen $args > /dev/null 2>&1; echo $?)"
done
