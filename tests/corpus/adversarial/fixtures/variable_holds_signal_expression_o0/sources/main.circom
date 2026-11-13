pragma circom 2.2.3;

// Variables holding linear and quadratic signal expressions.
template VarExpr() {
    signal input a;
    signal input b;
    signal output o;
    signal output p;
    var lin = a + 2 * b + 3;
    var quad = a * b;
    o <== lin * lin;
    p <== quad + lin;
}

component main = VarExpr();
