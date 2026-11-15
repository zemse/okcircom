pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var m = 21888242871839275222246405745257275088696311157297823662689037894645226208583;
    var x = 1 / m;
    c <== a * x;
}

component main = T();
