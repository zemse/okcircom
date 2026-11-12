pragma circom 2.2.3;

template IoPublicOutputsOnly() {
    signal input a[3];
    signal output first;
    signal output second;
    signal output third;
    first <== a[0];
    second <== a[1] * a[2];
    third <== first;
}

component main {public [a]} = IoPublicOutputsOnly();
