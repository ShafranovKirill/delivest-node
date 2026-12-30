FROM ubuntu:24.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 curl openssl openssh-server nftables fail2ban iproute2 libstdc++6
