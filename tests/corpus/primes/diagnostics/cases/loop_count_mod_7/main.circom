pragma circom 2.0.0;
template T() {
    signal input a;
    signal output c;
    var n = -1 % 7;
    signal s[8];
    s[0] <== a;
    for (var i = 1; i <= n; i++) {
        s[i] <== s[i - 1] * a;
    }
    c <== s[n];
}

component main = T();
