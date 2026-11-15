pragma circom 2.0.0;
function f(x) {
    if (x > 0) {
        return 1;
    }
    return 2;
}
template T() {
    signal input a;
    signal output c;
    signal s[f(2**254)];
    s[0] <== a;
    c <== s[0] * a;
}

component main = T();
