pragma circom 2.2.3;

// Arrays with a zero length declare no cells.
template ArrayZeroSize() {
    signal input a;
    signal output o;
    signal x[0];
    var v[0];
    component c[0];
    var w[2][0];
    o <== a;
}

component main = ArrayZeroSize();
