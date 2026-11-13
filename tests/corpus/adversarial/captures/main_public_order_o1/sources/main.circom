pragma circom 2.2.3;

// The public list names inputs in another order than their declarations, one of them an array.
template PublicOrder(n) {
    signal input a;
    signal input b[n];
    signal input c;
    signal input d;
    signal output o;
    var s = 0;
    for (var i = 0; i < n; i++) {
        s += b[i];
    }
    o <== (a + s) * (c + d);
}

component main {public [d, b]} = PublicOrder(2);
