pragma circom 2.2.3;
template U() {
    signal input x;
    signal output y;
    var p[2];
    var q = p + 1;
    y <== x;
}
