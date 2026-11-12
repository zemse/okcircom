pragma circom 2.2.3;

// Anonymous component statements of templates without outputs.
template IsBit() {
    signal input x;
    x * (x - 1) === 0;
}

template Equal() {
    signal input l;
    signal input r;
    l === r;
}

template AnonymousStatement() {
    signal input a;
    signal input b;
    signal output o;
    IsBit()(a);
    Equal()(r <== b, l <== a * a);
    IsBit()(b);
    o <== a + b;
}

component main = AnonymousStatement();
