#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 2 ]]; then
    echo "Использование: bash scripts/issue-lab6-certs.sh /путь/course-issuing-ca.p12 НОМЕР_БИЛЕТА" >&2
    exit 2
fi

course_store=$1
student_id=$2
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
root_cert=$project_dir/certs/rbpo-root-ca.crt
tls_dir=$project_dir/tls

if [[ ! -f $course_store ]]; then
    echo "Учебное хранилище не найдено: $course_store" >&2
    exit 1
fi
if [[ ! $student_id =~ ^[[:alnum:]_-]{3,48}$ ]]; then
    echo "Укажите полный номер билета буквами и цифрами. Допустимы дефис и подчёркивание." >&2
    exit 2
fi
if [[ -e $tls_dir ]]; then
    echo "Папка tls уже существует. Перенесите её в резервную копию перед повторным выпуском." >&2
    exit 1
fi

if [[ -z ${LAB6_COURSE_PASSWORD:-} ]]; then
    read -rsp 'Пароль course-issuing-ca.p12 из задания: ' LAB6_COURSE_PASSWORD
    echo
fi
if [[ -z ${TLS_KEY_STORE_PASSWORD:-} ]]; then
    read -rsp 'Новый пароль для garden-server.p12: ' TLS_KEY_STORE_PASSWORD
    echo
    read -rsp 'Повторите пароль: ' repeated_password
    echo
    if [[ $TLS_KEY_STORE_PASSWORD != "$repeated_password" ]]; then
        echo "Пароли не совпадают." >&2
        exit 1
    fi
fi
if [[ -z $TLS_KEY_STORE_PASSWORD ]]; then
    echo "Укажите пароль для garden-server.p12." >&2
    exit 1
fi

export LAB6_COURSE_PASSWORD TLS_KEY_STORE_PASSWORD
LAB6_WORK_PASSWORD=$(openssl rand -hex 32)
export LAB6_WORK_PASSWORD
temp_dir=$(mktemp -d "$project_dir/.tls.XXXXXXXX")
trap 'rm -rf -- "$temp_dir"' EXIT

openssl pkcs12 -in "$course_store" -passin env:LAB6_COURSE_PASSWORD \
    -clcerts -nokeys | openssl x509 -out "$temp_dir/course-issuing-ca.crt"
openssl verify -CAfile "$root_cert" "$temp_dir/course-issuing-ca.crt"
openssl pkcs12 -in "$course_store" -passin env:LAB6_COURSE_PASSWORD \
    -nocerts -passout env:LAB6_WORK_PASSWORD -out "$temp_dir/course-issuing-ca.key"

# У обоих новых сертификатов срок заканчивается до окончания срока их издателей.
ca_days=60
while (( ca_days >= 2 )); do
    required_seconds=$((ca_days * 86400 + 300))
    if openssl x509 -in "$root_cert" -checkend "$required_seconds" -noout >/dev/null &&
       openssl x509 -in "$temp_dir/course-issuing-ca.crt" -checkend "$required_seconds" -noout >/dev/null; then
        break
    fi
    ca_days=$((ca_days - 1))
done
if (( ca_days < 2 )); then
    echo "Для выпуска нужна действующая учебная цепочка со сроком не менее двух дней." >&2
    exit 1
fi

cat > "$temp_dir/extensions.cnf" <<'EOF'
[student_ca]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always

[server]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost,IP:127.0.0.1,IP:::1
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid:always
EOF

prepared_dir=$temp_dir/output
mkdir -- "$prepared_dir"

MSYS2_ARG_CONV_EXCL='/CN=' openssl req -new -newkey rsa:3072 -sha256 -utf8 \
    -subj "/CN=Garden Lab6 CA - $student_id/O=RBPO Lab6" \
    -passout env:LAB6_WORK_PASSWORD \
    -keyout "$temp_dir/student-ca.key" -out "$temp_dir/student-ca.csr"
openssl x509 -req -in "$temp_dir/student-ca.csr" -sha256 -days "$ca_days" \
    -CA "$temp_dir/course-issuing-ca.crt" -CAkey "$temp_dir/course-issuing-ca.key" \
    -passin env:LAB6_WORK_PASSWORD -set_serial "0x$(openssl rand -hex 16)" \
    -extfile "$temp_dir/extensions.cnf" -extensions student_ca \
    -out "$prepared_dir/garden-lab6-ca.crt"

MSYS2_ARG_CONV_EXCL='/CN=' openssl req -new -newkey rsa:2048 -sha256 -utf8 \
    -subj "/CN=Garden Lab6 HTTPS - $student_id/O=RBPO Lab6" \
    -passout env:LAB6_WORK_PASSWORD \
    -keyout "$temp_dir/server.key" -out "$temp_dir/server.csr"
openssl x509 -req -in "$temp_dir/server.csr" -sha256 -days "$((ca_days - 1))" \
    -CA "$prepared_dir/garden-lab6-ca.crt" -CAkey "$temp_dir/student-ca.key" \
    -passin env:LAB6_WORK_PASSWORD -set_serial "0x$(openssl rand -hex 16)" \
    -extfile "$temp_dir/extensions.cnf" -extensions server -out "$prepared_dir/garden-server.crt"

cp -- "$temp_dir/course-issuing-ca.crt" "$prepared_dir/"
cat "$prepared_dir/garden-lab6-ca.crt" "$prepared_dir/course-issuing-ca.crt" > "$temp_dir/intermediates.pem"
openssl verify -purpose sslserver -verify_hostname localhost -CAfile "$root_cert" \
    -untrusted "$temp_dir/intermediates.pem" "$prepared_dir/garden-server.crt"
cat "$temp_dir/intermediates.pem" "$root_cert" > "$temp_dir/cert-chain.pem"
openssl pkcs12 -export -name garden-lab6 -inkey "$temp_dir/server.key" \
    -passin env:LAB6_WORK_PASSWORD -in "$prepared_dir/garden-server.crt" \
    -certfile "$temp_dir/cert-chain.pem" -passout env:TLS_KEY_STORE_PASSWORD \
    -out "$prepared_dir/garden-server.p12"

mkdir -- "$tls_dir"
mv -- "$prepared_dir/"* "$tls_dir/"
echo "Сертификаты выпущены в папку tls. Для запуска укажите пароль хранилища в TLS_KEY_STORE_PASSWORD."
