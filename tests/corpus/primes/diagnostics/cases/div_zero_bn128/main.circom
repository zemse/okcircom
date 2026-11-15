pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var m = 21888242871839275222246405745257275088548364400416034343698204186575808495617;
    var x = 1 / m;
    c <== a * x;
}

component main = T();
