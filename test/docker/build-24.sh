#!/bin/bash

img=evernode/sashimono

# Noble Numbat (Ubuntu 24.04 + HotPocket 0.6.5 / OpenSSL 3)
docker build -t $img:hp.latest-ubt.24.04 -t $img:hp.0.6.5-ubt.24.04 -f ./Dockerfile.ubt.24.04 .
docker build -t $img:hp.latest-ubt.24.04-njs.20 -t $img:hp.0.6.5-ubt.24.04-njs.20 -f ./Dockerfile.ubt.24.04-njs .
