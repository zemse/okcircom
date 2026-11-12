pragma circom 2.2.3;

template ProbeConflictingConstants() {
    signal input a;
    signal fixed;
    signal output o;
    fixed <== 1;
    fixed === 2;
    o <== a * fixed;
}

component main = ProbeConflictingConstants();
