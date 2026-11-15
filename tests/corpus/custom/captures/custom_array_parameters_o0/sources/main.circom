pragma circom 2.2.3;
pragma custom_templates;

// Array arguments: flattened in parameter name order; G([5]) and G(5) share an instantiation name.
template custom G(z, arr) {
    signal input a;
    signal output o;
    o <-- a + arr;
}

template custom H(m, b) {
    signal input a;
    signal output o;
    o <-- a + m[1][0] + b;
}

template Main() {
    signal input a;
    signal output o;
    component g1 = G([5], 1);
    g1.a <== a;
    component g2 = G(5, 1);
    g2.a <== g1.o;
    component h = H([[1, 2], [3, 4]], 9);
    h.a <== g2.o;
    o <== h.o;
}

component main = Main();
