pragma circom 2.2.3;
pragma custom_templates;

// Custom components below ordinary subcomponents: uses follow the component tree, names sorted.
template custom Sq() {
    signal input a;
    signal output o;
    o <-- a * a;
}

template Inner(n) {
    signal input a;
    signal output o;
    component z = Sq();
    component y[n];
    z.a <== a;
    for (var i = 0; i < n; i++) {
        y[i] = Sq();
        y[i].a <== i == 0 ? z.o : y[i - 1].o;
    }
    o <== y[n - 1].o;
}

template Main() {
    signal input a;
    signal output o;
    component second = Inner(2);
    component first = Inner(1);
    first.a <== a;
    second.a <== first.o;
    o <== second.o * first.o;
}

component main = Main();
