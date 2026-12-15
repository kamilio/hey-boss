#!/bin/sh
set -eu
umask 077
wg genkey > /run/router.key
ip link add wg0 type wireguard
ip address add 10.77.0.1/24 dev wg0
ip -6 address add fd88::1/64 dev wg0
wg set wg0 private-key /run/router.key listen-port 51820 peer "$1" allowed-ips 10.77.0.2/32,fd88::2/128
ip link set wg0 mtu 1280 up
iptables -P FORWARD DROP
iptables -A FORWARD -i wg0 -d 10.254.254.1 -j ACCEPT
iptables -A FORWARD -o wg0 -s 10.254.254.1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
ip6tables -P FORWARD DROP
ip6tables -A FORWARD -i wg0 -d fd77::1 -j ACCEPT
ip6tables -A FORWARD -o wg0 -s fd77::1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
wg show wg0 public-key
