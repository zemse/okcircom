pragma circom 2.2.3;
pragma custom_templates;

// A custom template's knownness errors come before its custom template errors.
template custom G() {
    signal input a;
    signal output o;
    var x = a;
    signal s[x];
    o === a;
    o <-- a;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    g.a <== a;
    o <== g.o;
}

component main = Main();
