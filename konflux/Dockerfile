FROM quay.io/redhat-user-workloads/ose-osc-tenant/osc-podvm-payload@sha256:62853d87aae499e87b7db8dc2c746dd73c409ef13b7ac8bc257571431f598c9e as payload

FROM registry.redhat.io/ubi9/ubi-init:9.9-1797443400

RUN subscription-manager register --org "$(cat /activation-key/org)" --activationkey "$(cat /activation-key/activationkey)"

RUN dnf install -y \
cpio systemd-ukify jq openssl qemu-img libguestfs guestfs-tools libguestfs-tools virt-install qemu-kvm edk2-ovmf nc

COPY qemu.conf /etc/libvirt/qemu.conf

COPY --from=payload /podvm-binaries.tar.gz /payload/
COPY --from=payload /pause-bundle.tar.gz /payload/

# to make virt-customize work
ENV LIBGUESTFS_BACKEND=direct

