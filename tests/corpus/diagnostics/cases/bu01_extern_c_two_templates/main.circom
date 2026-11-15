pragma circom 2.2.3;

template extern_c E() {
    signal input a;
    signal output o;
    o <== a;
}

template extern_c F() {
    signal input a;
    signal output o;
    o <== a;
}

template Main() {
    signal input a;
    signal output o;
    component e = E();
    component f = F();
    e.a <== a;
    f.a <== e.o;
    o <== f.o;
}

component main = Main();
