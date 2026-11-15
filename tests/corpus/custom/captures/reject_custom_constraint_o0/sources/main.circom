pragma circom 2.2.3;
pragma custom_templates;

// CG02 for every <==, ==> and === in a custom template.
template custom G() {
    signal input a;
    signal output o;
    signal output p;
    o <== a * a;
    a * 2 ==> p;
    a === o;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o + g.p;
}

component main = Main();
