#!/bin/bash
readonly IGTF_CA_CERT_BASE_URL=https://repository.egi.eu/sw/production/cas/1/current/tgz/
readonly IGTF_CA_CERT_PATH=$HOME/.igtf_ca_cert
update_certificates() {
rm -rf ${IGTF_CA_CERT_PATH}
mkdir -p "${IGTF_CA_CERT_PATH}"
echo "Fetching the ca certificates... This can take a while"
local FILELIST="$(curl -s ${IGTF_CA_CERT_BASE_URL} | sed -n 's/^.*href="\(.*\.tar\.gz\)">.*$/\1/p')"
for file in ${FILELIST}; do
curl ${IGTF_CA_CERT_BASE_URL}/$file | tar xz --strip-components=1 -C "${IGTF_CA_CERT_PATH}"
done
}
update_certificates
